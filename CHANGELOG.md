# Changelog

Notable changes to the KilnCMS core, newest first. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html), interpreted for a
CMS core that downstream projects overlay:

- **major** — the overlay contract breaks. A `projects/<name>/` subproject that
  compiled against the previous version needs code changes: a renamed or
  removed `KilnCMS.CMS.Content` extension point, a changed `Kiln.Plugin`
  callback, a block schema version that isn't upcast automatically.
- **minor** — new capability, overlays keep compiling. May add migrations.
- **patch** — fixes only.

## How downstream projects read this file

Each release entry is a **summary**: one line per change, under
**Upgrade notes**, **Breaking**, **Known issues**, **Added**, **Changed**,
**Fixed**, **Security** and **Removed**, in that order. A minor or major
release opens with a link to its **What's new** guide under
[`docs/whats-new/`](https://github.com/The-Verscienta/kiln_cms/tree/main/docs/whats-new),
which walks through the release with examples and migration steps. Every
line links to the pull request that shipped it, and — where the entry was shortened — to its own
long-form entry under [`docs/changelog/`](https://github.com/The-Verscienta/kiln_cms/tree/main/docs/changelog), which holds the
reasoning as it was written when the change merged. A handful of entries argue
a choice that outlives their release; those live in
[`docs/decisions/`](https://github.com/The-Verscienta/kiln_cms/tree/main/docs/decisions) instead.

The sections that decide whether you can upgrade today are the first three:

- **Upgrade notes** — steps to perform against a *deployed* instance, and
  anything not reversible by rolling the pin back (a destructive migration, a
  rewritten column, a dropped config key).
- **Breaking** — an observable contract changed, or your overlay or deployment
  has to change to keep working.
- **Known issues** — bugs the release ships with: the symptom, who is
  affected, the workaround and the tracking issue.

`mix kiln.update` prints **only those**: the first two for every release
between your current pin and the target, and the target's known issues. A
release with none of them is "bump the pin, rebuild, redeploy" and nothing
else.

<!--
  Releases are cut from `main`; see docs/releasing.md.

  Entries accrete one per pull request and are condensed by script — write the
  entry however long it needs to be, then run:

      mix kiln.changelog --condense

  which moves the long form to docs/changelog/ and leaves the summary here.
  `mix kiln.changelog --check` runs in precommit and CI; it holds Unreleased
  entries to three lines and fails on an entry with nowhere to link, or on
  text in a section that is not part of a `- ` entry.
-->

## [Unreleased]

Long form: [docs/changelog/unreleased.md](docs/changelog/unreleased.md) —
the Unreleased entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

## [1.20.0] - 2027-01-01

Long form: [docs/changelog/v1.20.0.md](docs/changelog/v1.20.0.md) —
the 1.20.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.20.md](docs/whats-new/v1.20.md).

### Upgrade notes

- **After adding a business hours field to a repeating group or a flexible field, do not edit those records on v1.19 or earlier: the save drops the hours.**
  `business_hours` is also a reserved field type name now; an overlay type of that name must be renamed.
  ([long form](docs/changelog/v1.20.0.md#business-hours-rollback))

- **Before you roll back past this release, run `KilnCMS.Webhooks.UrlBackfill.revert()` on a running node of this release, or webhooks stop and are switched off. During a rolling deploy, don't add a webhook or change its URL.**
  Backups up to about ten minutes after the upgrade still hold full webhook URLs: if one may have been read, regenerate the URL at the provider and save it. Scrub staging clones again. Two migrations.
  ([#2794](https://github.com/The-Verscienta/kiln_cms/issues/2794) · [long form](docs/changelog/v1.20.0.md#webhook-urls-encrypted-upgrade))

- **Before the first node of this release starts, check that no mail job queued by a release before 1.11 is still waiting. Check again before you roll back.**
  This release cancels such a job; an older node still sends it, even to someone erased since. From 1.10 or earlier, step through 1.12.0 to 1.15.1 first and let the `mail` and `default` queues drain there.
  ([#3045](https://github.com/The-Verscienta/kiln_cms/issues/3045) · [long form](docs/changelog/v1.20.0.md#legacy-account-mail-args-removed-upgrade))

- **If you generate an API client from the OpenAPI file, regenerate it: a release item's `prior_state` is now an enum, not a string.**
  ([#4083](https://github.com/The-Verscienta/kiln_cms/issues/4083) · [long form](docs/changelog/v1.20.0.md#release-item-prior-state-upgrade))

### Breaking

- **Overlay code must read a webhook endpoint's URL with `KilnCMS.CMS.WebhookEndpoint.url/1`, and can't filter or sort endpoints by `url` any more.**
  ([#2794](https://github.com/The-Verscienta/kiln_cms/issues/2794) · [long form](docs/changelog/v1.20.0.md#webhook-url-reader))

### Known issues

- **After changes to a live page are published, asking for the page as it was at a later moment (`?as_of=`) can return the version before them.**
  Affects pages changed through a working copy. What visitors see now is right, and the version history holds every version.
  ([#4129](https://github.com/The-Verscienta/kiln_cms/issues/4129) · [long form](docs/changelog/v1.20.0.md#as-of-after-publish-changes))

### Added

- **A Business hours field type: a row per day, breaks, special dates, a note and "by appointment only".**
  ([#4128](https://github.com/The-Verscienta/kiln_cms/issues/4128) · [long form](docs/changelog/v1.20.0.md#business-hours))

- **Opening hours can be pasted into a Business hours field as text, and fill the week in.**
  Unclear text, and hours under a heading such as "Christmas week", wait for you. Times already there are kept.
  ([#4146](https://github.com/The-Verscienta/kiln_cms/issues/4146) · [long form](docs/changelog/v1.20.0.md#business-hours-paste))

- **Special dates can be a range, such as a summer closure, and business hours can name their time zone.**
  ([long form](docs/changelog/v1.20.0.md#business-hours-date-ranges))

- **`GET /api/content/:type/:slug/open-now` says whether each place in a document is open at this moment, and when that changes.**
  It also says why a place is closed, whether it closes soon and today's hours. The editor shows the same. Without a time zone, opening times are `unknown`.
  ([long form](docs/changelog/v1.20.0.md#business-hours-open-now))

- **Public business hours appear in the page's JSON-LD as schema.org opening hours.**
  ([#4128](https://github.com/The-Verscienta/kiln_cms/issues/4128) · [long form](docs/changelog/v1.20.0.md#business-hours-json-ld))

- **Add one special date, such as a public holiday, to many locations' business hours at once.**
  In one record, or in every record ticked in the content list, with a preview of what it overwrites, and undo.
  ([#4147](https://github.com/The-Verscienta/kiln_cms/issues/4147) · [long form](docs/changelog/v1.20.0.md#business-hours-bulk-special-date))

- **Repeating groups and flexible items take addresses, business hours, links and plugin field types.**
  Each of a clinic's locations can have its own address and hours. A removed plugin's values stay in their rows.
  ([#4118](https://github.com/The-Verscienta/kiln_cms/issues/4118) · [long form](docs/changelog/v1.20.0.md#composite-sub-fields))

- **The content list has an Unpublished changes view: published content edited since and not yet republished.**
  Also a checkbox under **More filters**, to combine with the others.
  ([#4114](https://github.com/The-Verscienta/kiln_cms/issues/4114) · [long form](docs/changelog/v1.20.0.md#unpublished-changes-filter))

- **Publish the unpublished changes of many live records at once, with Publish changes on the content list's bulk bar.**
  For whoever may publish. It reports what was published, skipped and refused, and refuses a change to a safety field.
  ([#4148](https://github.com/The-Verscienta/kiln_cms/issues/4148) · [long form](docs/changelog/v1.20.0.md#bulk-publish-changes))

- **Kiln warns at boot when the mailer's TLS options can't work together: TLS 1.2 only, next to an option that needs TLS 1.3.**
  Every email sent with STARTTLS then fails with `tls_failed`.
  ([#4074](https://github.com/The-Verscienta/kiln_cms/issues/4074) · [long form](docs/changelog/v1.20.0.md#mailer-tls-options-warning))

### Changed

- **On a touch screen, buttons, fields, checkboxes and radios are larger, on public pages too.**
  Kit controls and fields are at least 44px high, formatting buttons 36px, other buttons and checkboxes 28px. Mouse layouts are unchanged. If your own CSS sizes these controls, check a phone.
  ([#4113](https://github.com/The-Verscienta/kiln_cms/issues/4113) · [long form](docs/changelog/v1.20.0.md#touch-targets))

- **Buttons, tabs, menu items and sidebar links show when they are pressed.**
  ([#4113](https://github.com/The-Verscienta/kiln_cms/issues/4113) · [long form](docs/changelog/v1.20.0.md#pressed-states))

- **Confirmations ask in Kiln's own dialog instead of the browser's box, and the button names the action.**
  Destructive ones are red and start on Cancel. A browser test of your own that accepts a native dialog in the console has to click the button instead. In a plugin, add `data-confirm-action` beside `data-confirm`, or the button says "Continue".
  ([#4144](https://github.com/The-Verscienta/kiln_cms/issues/4144) · [long form](docs/changelog/v1.20.0.md#confirm-dialog))

- **The system's Increase Contrast setting now strengthens secondary text, accents and borders.**
  ([#4113](https://github.com/The-Verscienta/kiln_cms/issues/4113) · [long form](docs/changelog/v1.20.0.md#increase-contrast))

- **Account mail, invitations and newsletter confirmations queued by a release before 1.11 are canceled instead of sent.**
  They are listed as "not sent" on `/editor/mail` and, for a site's mail, `/editor/site-mail`. An overlay that inserts `KilnCMS.Mail.DeliveryWorker` jobs itself must use `KilnCMS.Mail.enqueue!/2`.
  ([#3045](https://github.com/The-Verscienta/kiln_cms/issues/3045) · [long form](docs/changelog/v1.20.0.md#legacy-account-mail-args-removed))

- **The API reference lists the values of a release item's `prior_state`.**
  ([#4083](https://github.com/The-Verscienta/kiln_cms/issues/4083) · [long form](docs/changelog/v1.20.0.md#release-item-prior-state-values))

### Fixed

- **An address or another field of several inputs is no longer refused because some of its inputs were not touched.**
  ([#4118](https://github.com/The-Verscienta/kiln_cms/issues/4118) · [long form](docs/changelog/v1.20.0.md#unused-part-markers))

- **Secondary text across the console was too faint in the light theme.**
  It now reaches at least 4.5:1, WCAG AA; much of it was 4.1:1 and some 1.9:1.
  ([#4113](https://github.com/The-Verscienta/kiln_cms/issues/4113) · [long form](docs/changelog/v1.20.0.md#console-muted-text))

- **When the admin allowlist refuses a console page's live connection, the page now says why and keeps unsaved text.**
  Before, it reloaded once and ended on "Access denied". Usual cause: a network with IPv4 and IPv6 of which only one is listed.
  ([#4093](https://github.com/The-Verscienta/kiln_cms/issues/4093) · [long form](docs/changelog/v1.20.0.md#refused-live-connection))

- **`mix kiln.crypto.check` no longer reports a site edge that leaves out TLS 1.3's optional middlebox message as refusing post-quantum key exchange.**
  When that message is what stops the Postgres connection, the check says so and how to fix it.
  ([#4075](https://github.com/The-Verscienta/kiln_cms/issues/4075) · [long form](docs/changelog/v1.20.0.md#crypto-check-middlebox))

- **Rolling back a content release refuses, and says why, when an item's earlier state is one this version of Kiln doesn't know.**
  The release page now shows why a rollback failed, and at which document.
  ([#4083](https://github.com/The-Verscienta/kiln_cms/issues/4083) · [long form](docs/changelog/v1.20.0.md#release-rollback-unknown-state))

- **Content exports say how many records they left out because this version doesn't know their state.**
  ([#4084](https://github.com/The-Verscienta/kiln_cms/issues/4084) · [long form](docs/changelog/v1.20.0.md#export-unknown-state))

- **The console shows an invitation's unknown tier, or an unknown membership status, as stored.**
  ([#4084](https://github.com/The-Verscienta/kiln_cms/issues/4084) · [long form](docs/changelog/v1.20.0.md#unknown-tier-and-status))

### Security

- **One batched `/mcp` request could run any number of tool calls and count once against the API rate limit.**
  Affects 1.15.1 up to 1.19.1, and needs a valid API key. A batch may now carry 10 messages at most, and each is charged.
  ([GHSA-rcfq-x74f-32c7](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-rcfq-x74f-32c7) · [long form](docs/changelog/v1.20.0.md#mcp-batch-limit))

- **One `/mcp` tool call could filter or sort by thousands of conditions and count once against the API rate limit.**
  Affects 0.5.0 up to 1.19.1, and needs a valid API key. `/mcp` now has a limit of 200, as GraphQL and JSON:API have.
  ([GHSA-5cgg-mj6h-w3fw](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-5cgg-mj6h-w3fw) · [long form](docs/changelog/v1.20.0.md#mcp-filter-limit))

- **Public GraphQL search took text of any length, without signing in, and one request could keep the database busy.**
  Affects 0.5.0 up to 1.19.1. A search now takes 500 characters: GraphQL, JSON:API and MCP refuse a longer one, `/api/search` and `/api/ask` shorten it.
  ([GHSA-r27p-cxpx-j5w9](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-r27p-cxpx-j5w9) · [long form](docs/changelog/v1.20.0.md#search-text-limit))

- **Webhook URLs are encrypted in the database, and the delivery log keeps only the masked form.**
  For Slack, Teams, Discord and Zapier the URL is the credential. The staging scrub now replaces every webhook URL and signing secret.
  ([#2794](https://github.com/The-Verscienta/kiln_cms/issues/2794) · [long form](docs/changelog/v1.20.0.md#webhook-urls-encrypted))

## [1.19.1] - 2026-12-30

Long form: [docs/changelog/v1.19.1.md](docs/changelog/v1.19.1.md) —
the 1.19.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **With `signing_key: :dkim`, save `GET /api/provenance/public-key` outside the database before you upgrade. With several sites, set `KILN_CONSOLE_HOST` before you rotate the mail key.**
  The first answers `503` until that key is settled, and without the second it can't be rotated. Don't hold the upgrade back for the host.
  ([long form](docs/changelog/v1.19.1.md#before-1-19-1-upgrade))

- **If Kiln stores your mail signing key, rotate it on `/editor/mail` once every node runs this release, publish the new DNS record, and delete the old one after a few days.**
  With `signing_key: :dkim`, wherever the key is kept, content is served unsigned until you rotate the key, or accept it after comparing its id with your DNS record or an older copy. Retire or revoke the old key.
  ([long form](docs/changelog/v1.19.1.md#mail-key-settle-upgrade))

- **Then fire everything again, so that each content signature names its own page, and purge `/api/provenance/*` at your CDN.**
  `mix kiln.refire_all`, or `KilnCMS.Firing.Sweep.run()`. Coming from a release before 1.19.0, first run `KilnCMS.Provenance.GenerateMlDsaKeyWorker.perform(%Oban.Job{})` on the server, or content gets one signature instead of two.
  ([long form](docs/changelog/v1.19.1.md#manifest-fire-again-upgrade))

- **With several sites and no `KILN_CONSOLE_HOST`, *Export my data* covers only the site it is downloaded on.**
  Set `KILN_CONSOLE_HOST` to offer the whole file, or make it on the server.
  ([long form](docs/changelog/v1.19.1.md#export-one-site-upgrade))

- **To go back to 1.19.0, change the image only, and leave the migrations in place.**
  1.19.0 can't read a stored mail key generated or accepted on this release. Mail, and content signed with that key, is unsigned until you upgrade again.
  ([long form](docs/changelog/v1.19.1.md#roll-back-1-19-1-upgrade))

### Fixed

- **A cron backup beside a malformed checksum file was shown as good, although `restore.sh` refuses it.**
  History now shows it as Failed, "malformed checksum sidecar", including ones already imported, and retention keeps an older good backup. If your own script writes paths into the `.sha256` files, that is every backup.
  ([#4099](https://github.com/The-Verscienta/kiln_cms/issues/4099) · [long form](docs/changelog/v1.19.1.md#backup-malformed-sidecar))

### Security

- **Someone who could write to the database could take the stored mail signing key, or choose the key that content is signed with.**
  Affects 0.5.0 up to 1.19.0.
  ([GHSA-h2jc-x98f-fpx8](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-h2jc-x98f-fpx8) · [long form](docs/changelog/v1.19.1.md#mail-key-sealed))

- **A signature copied from one page to another in the database was still reported as `verified`.**
  Affects 1.7.0 up to 1.19.0. Such an answer is now `unverifiable`, with the reason `other_document`.
  ([GHSA-m6qw-8mf7-4457](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-m6qw-8mf7-4457) · [long form](docs/changelog/v1.19.1.md#manifest-made-for))

- **With several sites on one installation, a script that a site's admin added could read a signed-in visitor's data on the other sites, from the account export.**
  Affects 0.5.0 up to 1.19.0, where `KILN_CONSOLE_HOST` is not set.
  ([GHSA-xpwq-grx2-53qm](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-xpwq-grx2-53qm) · [long form](docs/changelog/v1.19.1.md#export-one-site))

## [1.19.0] - 2026-12-29

Long form: [docs/changelog/v1.19.0.md](docs/changelog/v1.19.0.md) —
the 1.19.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.19.md](docs/whats-new/v1.19.md).

### Upgrade notes

- **Before you upgrade, list every proxy in `TRUSTED_PROXIES`, private ones too, and set `TRUSTED_PROXY_HEADER` if your proxy writes only `X-Real-IP`, `X-Client-IP` or `Forwarded`. Otherwise the admin allowlist and API keys bound to networks refuse everyone.**
  Concerns deployments that set `TRUSTED_PROXIES` or `CLIENT_IP_HEADER`. The way back in: `bin/kiln_cms rpc 'KilnCMS.Release.admin_allowlist(clear: true)'`. No migration.
  ([long form](docs/changelog/v1.19.0.md#only-listed-proxies-upgrade))

- **If visitors connect to Kiln directly and `KILN_SCANNER_BLOCKING` is on, set `TRUSTED_PROXIES=none`.**
  Never set it behind a proxy, load balancer or CDN. No migration.
  ([long form](docs/changelog/v1.19.0.md#trusted-proxies-none-upgrade))

- **If Kiln generated your RSA signing key, save `GET /api/provenance/public-key` outside the database before you upgrade. Once every node runs this release, accept the key only if its id matches that copy. Until then content is served unsigned.**
  Then, in this order: `KilnCMS.Release.repair_formatted_values()` and `KilnCMS.Firing.Sweep.run()`. The repair also starts by itself about ten minutes after boot. No match or no copy: mount your own key instead. A mounted key isn't affected.
  ([long form](docs/changelog/v1.19.0.md#stored-rsa-key-upgrade))

- **Fire content that has no stored provenance manifest again, once every node runs this release, and purge `/api/provenance/*` at your CDN.**
  The endpoints no longer sign on request. `mix kiln.provenance.coverage` says how much is unsigned.
  ([long form](docs/changelog/v1.19.0.md#unsigned-content-upgrade))

- **A migration cuts quoted requests out of stored delivery, provider and job errors, and it can't be undone.**
  Stop the old nodes first if you can, and replace any credential that may have been stored. Webhook URLs that need percent-encoding are refused on save.
  ([long form](docs/changelog/v1.19.0.md#fetch-error-detail-upgrade))

- **Formatted text stored by earlier releases is cleaned after the upgrade, and `a < b` in it is stored as `a &lt; b`.**
  API filters with `<` stop matching it. Changed pages are fired again, with webhook events and CDN purges; rebuild a static site you build by hand. No migration.
  ([long form](docs/changelog/v1.19.0.md#formatted-text-repair-upgrade))

- **Check your API clients' queries: GraphQL, JSON:API and subscriptions now refuse some that filter or sort by too much.**
  Use a narrower filter, a smaller page or fewer sort keys. JSON:API answers `400` `filter_too_complex`.
  ([long form](docs/changelog/v1.19.0.md#filter-limits-upgrade))

- **Give each field in a GraphQL query its own alias if you ask for it twice with different arguments.**
  Such a query now gets `Fields conflict: …`. Before, only one of the two was answered.
  ([long form](docs/changelog/v1.19.0.md#one-field-per-key-upgrade))

- **API clients: after `temporarily_unavailable`, look before you send a write again, because the record may have been stored.**
  A second create can make a second document. GraphQL subscribers should read again after a gap.
  ([long form](docs/changelog/v1.19.0.md#temporarily-unavailable-upgrade))

- **Check public custom fields that copy a private field as their default: Kiln stops copying, but doesn't change stored values.**
  The long form has a query that lists them. If the public field is required, a create that relied on the copy is refused.
  ([long form](docs/changelog/v1.19.0.md#private-default-copies-upgrade))

- **Confirmation emails no longer repeat text a visitor typed: `Thanks, [field:name]!` is sent as `Thanks, !`.**
  Look for a warning on each form's **Confirmations** tab and reword the text. No migration.
  ([long form](docs/changelog/v1.19.0.md#autoresponder-typed-text-upgrade))

- **Media files you restricted to an audience before this upgrade aren't checked again for a public copy.**
  Search the logs for `is no longer used but could not be deleted` and delete those files by hand. One expand-only migration.
  ([long form](docs/changelog/v1.19.0.md#restricted-media-public-copy-upgrade))

- **With `KILN_CRYPTO_PROFILE=pq_required`, form notification mail stops holding the submitted answers: it holds only a link, which only an administrator of the site can open. Before you upgrade, check who receives each form's mail.**
  To mail a form's answers again, choose "The submitted answers" on it. Older servers ignore the setting: finish the deploy before relying on it, and read the long form before a rollback. One expand-only migration.
  ([#3826](https://github.com/The-Verscienta/kiln_cms/issues/3826) · [long form](docs/changelog/v1.19.0.md#form-mail-link-upgrade))

- **With `KILN_CRYPTO_PROFILE=pq_required`, push notifications stop saying what happened: they say only "New notification", without the site's icon.**
  Set `KILN_PUSH_PAYLOAD=full` before you upgrade to keep today's text. No migration.
  ([#3825](https://github.com/The-Verscienta/kiln_cms/issues/3825) · [long form](docs/changelog/v1.19.0.md#minimal-push-payloads-upgrade))

- **With `KILN_CRYPTO_PROFILE=pq_required`, mail to your team about reviews, publishing, comments and tasks stops naming the document, the people and the comment: it holds only a link to Kiln.**
  Set `KILN_WORKFLOW_MAIL_CONTENTS=full` before you upgrade to keep today's mail. No migration.
  ([long form](docs/changelog/v1.19.0.md#minimal-workflow-mail-upgrade))

- **Decide whether site admins may add a human-verification provider to their own forms.**
  They can after this upgrade, even where you set up no provider; `CHALLENGE_FORMS=false` rules it out. One migration, which only adds a table.
  ([#2505](https://github.com/The-Verscienta/kiln_cms/issues/2505) · [long form](docs/changelog/v1.19.0.md#site-own-human-verification-keys-upgrade))

- **Check the log for `erasure backfill canceled paid membership` after the first boot.**
  A background job cancels, in Kiln only, paid memberships that already erased accounts still hold. Cancel each one's subscription at the payment provider.
  ([#3991](https://github.com/The-Verscienta/kiln_cms/issues/3991) · [long form](docs/changelog/v1.19.0.md#erasure-backfill-paid-memberships))

- **Upgrading from 1.10 or earlier: step through a release from 1.12.0 to 1.15.1 first, and let the `mail` and `default` queues drain there.**
  This release cancels workflow and task mail queued by a release before 1.11 instead of sending it, and rolling back cannot resend it.
  ([#3888](https://github.com/The-Verscienta/kiln_cms/issues/3888) · [long form](docs/changelog/v1.19.0.md#legacy-notification-mail-args-removed-upgrade))

- **Check that held uploads can still be published: S3 credentials must be able to read the public bucket, and local storage's public directory must hold its files.**
  Otherwise new audio and video uploads stay held, and a restricted item can't be made public.
  ([#4020](https://github.com/The-Verscienta/kiln_cms/issues/4020) · [long form](docs/changelog/v1.19.0.md#unmounted-public-volume-upgrade))

- **Upgrade with your media volumes mounted; a media volume that every deploy empties must become one that lasts, or uploads fail after each deploy.**
  With your own Oban `queues:` list, `media_maintenance` must be in it. One migration, which only adds a table.
  ([#4024](https://github.com/The-Verscienta/kiln_cms/issues/4024) · [long form](docs/changelog/v1.19.0.md#media-storage-markers-upgrade))

- **Check API clients that treat not-found on a write as "gone".**
  A content update or workflow call that loses a race now answers `409` `conflict` (GraphQL code `conflict`): read the record again and retry.
  ([#4030](https://github.com/The-Verscienta/kiln_cms/issues/4030) · [long form](docs/changelog/v1.19.0.md#api-write-conflict-upgrade))

- **An overlay with its own dependencies needs an up-to-date `config/project.lock` to build its image.**
  If you ship `config/project_deps.exs`, run `mix deps.get` in the core checkout and commit the lock before you rebuild.
  ([#3910](https://github.com/The-Verscienta/kiln_cms/issues/3910) · [long form](docs/changelog/v1.19.0.md#project-lock-check-upgrade))

- **Run `mix ash.migrate` (`site_registration.registration_closed`, `NOT NULL DEFAULT false`). Close registration on a site only once every node runs this release.**
  An older node ignores the switch and still takes sign-ups there, so a rollback reopens every closed site.
  ([long form](docs/changelog/v1.19.0.md#site-registration-closed-upgrade))

- **Check that your backup destination plugins answer at once.**
  What a plugin says about itself now gets one second. **Backups → Destinations** names any plugin that didn't answer.
  ([#4043](https://github.com/The-Verscienta/kiln_cms/issues/4043) · [long form](docs/changelog/v1.19.0.md#plugin-callbacks-deadline-upgrade))

- **Building Kiln yourself now needs Elixir 1.20.5 on OTP 29.2.1.**
  The Dockerfile brings its own, so an image build needs nothing. An overlay that builds from source should move its `.tool-versions` too. No migration.
  ([long form](docs/changelog/v1.19.0.md#toolchain-otp-29-2-upgrade))

- **If you generate GraphQL types from `GET /api/schema`, regenerating gives each list, group, image or other non-simple field a property of its own.**
  The `fields` property is gone. Files you already generated keep working.
  ([#3346](https://github.com/The-Verscienta/kiln_cms/issues/3346) · [long form](docs/changelog/v1.19.0.md#generated-graphql-fields-upgrade))

- **The first night after the upgrade starts deleting fediverse delivery log rows older than 30 days.**
  Only sites that use federation are affected. Export `federation_deliveries` first if you want to keep them.
  ([#4057](https://github.com/The-Verscienta/kiln_cms/issues/4057) · [long form](docs/changelog/v1.19.0.md#federation-delivery-prune-upgrade))

- **Kiln generates an ML-DSA-65 signing key about ten minutes after the first boot and stores it encrypted in your database, also where you mounted your RSA key.**
  It can't vouch for content without your RSA key, unless you revoke that one. To use your own instead, set `KILN_PROVENANCE_ML_DSA_KEY_FILE` in the same deploy. If Kiln generated your RSA key, accept that one first.
  ([#3829](https://github.com/The-Verscienta/kiln_cms/issues/3829) · [long form](docs/changelog/v1.19.0.md#ml-dsa-signing-key-upgrade))

- **Check each site's app icon: the nightly re-check now works.**
  A site whose icon can't be fetched goes back to the stock icon after two failed nights. Your servers need outbound HTTPS to the icon hosts.
  ([#4058](https://github.com/The-Verscienta/kiln_cms/issues/4058) · [long form](docs/changelog/v1.19.0.md#app-icon-recheck-upgrade))

- **Before anyone adds a File upload field to a form: set up ClamAV (`CLAMAV_HOST` or `CLAMAV_SOCKET`), qpdf 11.10 or newer and private storage, and turn on human verification for the form.**
  Without them uploads are off. Add file fields only once every node runs this release; before a rollback, switch off the forms that need a file. No migration.
  ([#2263](https://github.com/The-Verscienta/kiln_cms/issues/2263) · [long form](docs/changelog/v1.19.0.md#form-file-field-upgrade))

- **If `config/project.exs` forces TLS 1.2 on the mailer (`tls_options: [versions: [:"tlsv1.2"]]`), remove that override before you upgrade.**
  With it, every send through the operator's SMTP relay fails with `tls_failed`. A `middlebox_comp_mode: false` override there may go too; leaving it is harmless.
  ([#4053](https://github.com/The-Verscienta/kiln_cms/issues/4053) · [long form](docs/changelog/v1.19.0.md#smtp-tls-override-upgrade))

- **A backup key without `s3:DeleteObject` no longer produces a retention failure notice: the pass ends "ok" with a warning in the run's log.**
  Watch `kiln_cms_backups_retention_store_kept_count` instead. In a bucket that keeps versions, grant `s3:ListBucketVersions` and `s3:DeleteObjectVersion` together, or neither.
  ([#3918](https://github.com/The-Verscienta/kiln_cms/issues/3918) · [long form](docs/changelog/v1.19.0.md#s3-retention-versions-upgrade))

- **API clients that validate against the OpenAPI document strictly: after a rollback to this release, `state` and `audience` can answer a value outside the documented list.**
  Accounts and records holding such a value then need an admin; a role chosen or an audience dropped here is not put back by rolling forward. No migration.
  ([#3508](https://github.com/The-Verscienta/kiln_cms/issues/3508) · [long form](docs/changelog/v1.19.0.md#roles-audiences-and-states-upgrade))

- **If a script confirms an admin allowlist, pass `socket_ip` as well as `client_ip`. Save any list that is waiting for confirmation again after the upgrade.**
  Lists that lapsed under an earlier release are recorded in the security log at the first run after the upgrade. One expand-only migration.
  ([#3941](https://github.com/The-Verscienta/kiln_cms/issues/3941) · [long form](docs/changelog/v1.19.0.md#admin-allowlist-confirmation-upgrade))

- **A field sync file that uses the new sub-field and link-field inputs is refused by 1.18.x and older.**
  After a rollback, the older release draws the default input and clears the choice the next time that field is saved. No migration.
  ([#3944](https://github.com/The-Verscienta/kiln_cms/issues/3944) · [long form](docs/changelog/v1.19.0.md#row-editor-inputs-upgrade))

- **After a rescan has added a backup from a destination, don't roll back past v1.14.0.**
  Older releases can't read that entry in History. v1.14.0 to v1.18.1 can. No migration.
  ([#3838](https://github.com/The-Verscienta/kiln_cms/issues/3838) · [long form](docs/changelog/v1.19.0.md#backup-rescan-rollback))

- **A new security alert kind, `form_check_unusable`, is on by default; existing webhook endpoints don't receive it until an admin ticks it, and a site whose alerts go only by webhook reads Review on the security posture page until then.**
  No migration, no setting.
  ([#4017](https://github.com/The-Verscienta/kiln_cms/issues/4017) · [long form](docs/changelog/v1.19.0.md#form-check-unusable-alert-upgrade))

- **Old "Retraction not delivered" notices lose the full webhook URL, and that can't be undone. If you upgrade from a release before v1.10.0, stop the old nodes before you start the new ones.**
  One data migration; rolling back does not bring the URLs back. From v1.10.0 on, a rolling upgrade is fine.
  ([#2795](https://github.com/The-Verscienta/kiln_cms/issues/2795) · [long form](docs/changelog/v1.19.0.md#old-retraction-notices-upgrade))

### Breaking

- **The provenance endpoints no longer sign on request: for content with no stored manifest, `GET /api/provenance/:type/:slug` answers `404` `unsigned`, and its `/verify` answers `"verified": false`.**
  Before, they answered for a manifest made for the request, or `503` without a key.
  ([long form](docs/changelog/v1.19.0.md#provenance-stored-manifest-only))

- **GraphQL and JSON:API refuse a request whose filters or sort cost too much: filters on built-in columns now count toward the limit of 200.**
  JSON:API answers `400` `filter_too_complex`. Subscriptions take at most 10 conditions and 5 sort keys.
  ([long form](docs/changelog/v1.19.0.md#filter-limits))

### Added

- **Security posture shows when a site's own human-verification settings can't be used.**
  A missing provider or an unreadable secret key is listed under **This site**, without waiting for someone to send a form.
  ([#4097](https://github.com/The-Verscienta/kiln_cms/issues/4097) · [long form](docs/changelog/v1.19.0.md#posture-site-human-verification))

- **The content editor's History panel lists a document's recent saves under Changes, and shows the blocks as any of them left the document.**
  Read-only: who saved, when, and how many blocks were edited, added, removed or moved. For whoever can read the document's version history.
  ([long form](docs/changelog/v1.19.0.md#editor-changes-list))

- **The release image carries a signed statement of where it was built, and publishing it waits for a maintainer's approval.**
  `gh attestation verify` checks an image against this repository's release workflow and the version's tag. Images up to 1.18.1 have none.
  ([#3909](https://github.com/The-Verscienta/kiln_cms/issues/3909) · [long form](docs/changelog/v1.19.0.md#release-image-provenance))

- **Each release image carries a signed release manifest, a release can be withdrawn with a signed statement, and the System page marks a newer release that is a security fix.**
  Nothing acts on the manifest yet. A patch release may no longer carry a contract-phase migration.
  ([long form](docs/changelog/v1.19.0.md#release-manifest))

- **The database gains the upgrade request and the upgrade report, the first in-app piece of one-button upgrades.**
  Nothing uses them yet. One expand-only migration adds two tables; the installation's security log gains six entry types.
  ([long form](docs/changelog/v1.19.0.md#upgrade-requests))

- **The updater has a credential of its own and three Experimental endpoints, the second in-app piece of one-button upgrades.**
  Nothing calls them yet. A restore revokes the credential. One expand-only migration adds a table.
  ([#4072](https://github.com/The-Verscienta/kiln_cms/issues/4072) · [long form](docs/changelog/v1.19.0.md#updater-credential))

- **The image has a policy command, `bin/upgrade-policy`, that decides whether an upgrade may go ahead: the third in-app piece of one-button upgrades.**
  Experimental, and nothing calls it yet. Do not run the release workflow twice for one tag. No migration.
  ([#4103](https://github.com/The-Verscienta/kiln_cms/issues/4103) · [long form](docs/changelog/v1.19.0.md#upgrade-policy-command))

- **Backup setup has an Encryption step: it checks a key you made offline, or makes one and shows it once, then says what to set on each server.**
  Recommended, not required; encryption is still turned on by the `BACKUP_ENCRYPTION_*` variables and a restart. No migration.
  ([#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824) · [long form](docs/changelog/v1.19.0.md#backup-setup-encryption-step))

- **A form's notification email can leave the submitted answers out and hold only a link to the form's entries: "What the email contains", on the form's Notifications tab.**
  Only an administrator of the site can open the link. Unless `KILN_CRYPTO_PROFILE=pq_required` is set, forms go on mailing the answers until you change them.
  ([#3826](https://github.com/The-Verscienta/kiln_cms/issues/3826) · [long form](docs/changelog/v1.19.0.md#form-mail-without-answers))

- **Push notifications can say nothing about what happened: `KILN_PUSH_PAYLOAD=minimal` sends the same line for every event and opens the inbox.**
  Unless `KILN_CRYPTO_PROFILE=pq_required` is set, they go on naming the event and the content type.
  ([#3825](https://github.com/The-Verscienta/kiln_cms/issues/3825) · [long form](docs/changelog/v1.19.0.md#minimal-push-payloads))

- **The inbox says when you have unread notifications on your other sites, such as "3 unread on Clinic B", with a link to that site's inbox.**
  For editors and admins of several sites. Without `KILN_CONSOLE_HOST` it doesn't say which site or how many.
  ([#3825](https://github.com/The-Verscienta/kiln_cms/issues/3825) · [long form](docs/changelog/v1.19.0.md#inbox-other-sites))

- **Mail about reviews, publishing, comments and tasks can leave out titles, names and comments: `KILN_WORKFLOW_MAIL_CONTENTS=minimal` sends only a link to Kiln.**
  Unless `KILN_CRYPTO_PROFILE=pq_required` is set, this mail stays as it was.
  ([long form](docs/changelog/v1.19.0.md#minimal-workflow-mail))

- **A JSON:API query string can carry several `custom_where` conditions.**
  Number them: `custom_where[0][name]=price&custom_where[0][int][gt]=10&custom_where[1][name]=color&custom_where[1][string][eq]=red`.
  ([#2912](https://github.com/The-Verscienta/kiln_cms/issues/2912) · [long form](docs/changelog/v1.19.0.md#custom-where-several-conditions))

- **A site admin can give their site's public forms their own human-verification provider and keys, or turn the check off for the whole site.**
  At **Configure → Integrations → Human verification**. Sign-in and registration keep the operator's keys.
  ([#2505](https://github.com/The-Verscienta/kiln_cms/issues/2505) · [long form](docs/changelog/v1.19.0.md#site-own-human-verification-keys))

- **The security log records changes to field grants, of a role, a member or an account, and to webhook endpoints: added, deleted, given another URL, switched on or off, or subscribed to other events.**
  Counts and who did it, never a field name, URL or secret. An endpoint that starts receiving unpublished content has those events named. A form entry key rename now names its old and new key.
  ([#3800](https://github.com/The-Verscienta/kiln_cms/issues/3800) · [#4031](https://github.com/The-Verscienta/kiln_cms/issues/4031) · [long form](docs/changelog/v1.19.0.md#role-grant-and-webhook-endpoint-events))

- **The change-password form and first-run setup show the breached-password hint.**
  ([#3803](https://github.com/The-Verscienta/kiln_cms/issues/3803) · [long form](docs/changelog/v1.19.0.md#breached-password-hint-settings-setup))

- **A site admin can close registration on their own site: Registrations → Settings → "Close registration on this site".**
  No sign-ups, no first membership through the site's own single sign-on, and earlier unconfirmed sign-ups can't confirm. Invitations still work.
  ([#4050](https://github.com/The-Verscienta/kiln_cms/issues/4050) · [long form](docs/changelog/v1.19.0.md#site-registration-closed))

- **The security log records who downloaded form entries, a governance trail or the content health list.**
  ([#3816](https://github.com/The-Verscienta/kiln_cms/issues/3816) · [long form](docs/changelog/v1.19.0.md#form-entry-and-governance-export-events))

- **The personal-data export names the custom role on each site membership.**
  ([#3033](https://github.com/The-Verscienta/kiln_cms/issues/3033) · [long form](docs/changelog/v1.19.0.md#data-export-custom-role))

- **A malware scanner for file uploads to come: Kiln can talk to ClamAV's `clamd`, set with `CLAMAV_HOST` or `CLAMAV_SOCKET`.**
  Off by default. The File upload field on forms needs it.
  ([#2263](https://github.com/The-Verscienta/kiln_cms/issues/2263) · [long form](docs/changelog/v1.19.0.md#malware-scanner))

- **The security log records changes to a member's custom role, and who downloaded a translation file or the security log itself.**
  Role ids, never names. A webhook endpoint that starts receiving form answers has that named.
  ([#4042](https://github.com/The-Verscienta/kiln_cms/issues/4042) · [long form](docs/changelog/v1.19.0.md#custom-role-and-download-events))

- **Groundwork for file uploads on forms: private storage for a file attached to an entry, deleted with its entry.**
  Only site admins can download it. The File upload field stores its files here. One migration, which only adds a table.
  ([#2263](https://github.com/The-Verscienta/kiln_cms/issues/2263) · [long form](docs/changelog/v1.19.0.md#form-entry-files))

- **Kiln can store, publish and check ML-DSA-65 content-signing keys.**
  New in the API: `additional_keys` on `/api/provenance/public-key`, and `signatures`, the outcome of each signature, on both verify endpoints. One expand-only migration.
  ([#3829](https://github.com/The-Verscienta/kiln_cms/issues/3829) · [long form](docs/changelog/v1.19.0.md#ml-dsa-content-signing-keys))

- **Published content is signed with post-quantum ML-DSA-65 as well as RSA, and `KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES` can require both.**
  Off by default, and then an RSA signature alone still counts. Re-fire all content before you turn it on. `KILN_PROVENANCE_ML_DSA_KEY_FILE` mounts a key of your own.
  ([#3829](https://github.com/The-Verscienta/kiln_cms/issues/3829) · [long form](docs/changelog/v1.19.0.md#ml-dsa-signed-manifests))

- **A form can take a file: the new File upload field.**
  One file per field on Kiln's HTML forms, taken only after a passed human check, then scanned, cleaned and kept private. Site admins download it from the Entries tab.
  ([#2263](https://github.com/The-Verscienta/kiln_cms/issues/2263) · [long form](docs/changelog/v1.19.0.md#form-file-field))

- **A platform admin can rotate the ML-DSA-65 key Kiln generated, at Configure → Outbound → Content signing or from a shell, and what the old key signed keeps verifying.**
  Save the new public key outside the database. Rotating doesn't revoke: if the key leaked, also list its id in `KILN_PROVENANCE_REVOKED_KEY_IDS`. No migration.
  ([#3829](https://github.com/The-Verscienta/kiln_cms/issues/3829) · [long form](docs/changelog/v1.19.0.md#ml-dsa-key-rotation))

- **Kiln tells a site's admins when a withdrawn page is still shown.**
  When a page check ends "Still shown" after a withdrawal, they get a notification, and an email if they have webhook failure emails on.
  ([#3980](https://github.com/The-Verscienta/kiln_cms/issues/3980) · [long form](docs/changelog/v1.19.0.md#withdrawn-page-still-shown))

- **Rescan finds backups on your destinations that aren't in History, and adds them.**
  Select **Rescan** on the Backups page, or run `bin/backup rescan --destinations`. An added backup is never deleted automatically, and its entry can't be removed.
  ([#3838](https://github.com/The-Verscienta/kiln_cms/issues/3838) · [long form](docs/changelog/v1.19.0.md#backup-rescan-destinations))

- **More editor inputs inside rows, items and connections.**
  A number with a minimum and a maximum can be a slider, an item's relationship a dropdown list, and a link field radio buttons, buttons or a several-lines box.
  ([#3944](https://github.com/The-Verscienta/kiln_cms/issues/3944) · [long form](docs/changelog/v1.19.0.md#row-editor-inputs))

- **A site's admins get a security alert, `form_check_unusable`, when the site's own human-verification settings can't be used and its forms hold every entry in Spam.**
  Once per site until the settings are saved again. On by default for bell and email; webhooks must opt in.
  ([#4017](https://github.com/The-Verscienta/kiln_cms/issues/4017) · [long form](docs/changelog/v1.19.0.md#form-check-unusable-alert))

- **The API key form warns when Kiln may not see the caller's real address.**
  It shows while you enter networks behind a proxy Kiln isn't set up to trust, and doesn't block creating the key.
  ([#3942](https://github.com/The-Verscienta/kiln_cms/issues/3942) · [long form](docs/changelog/v1.19.0.md#api-key-form-proxy-warning))

- **`TRUSTED_PROXIES=none` says that visitors connect to Kiln directly.**
  Smart 404 blocking then also counts requests with a forwarding header, and `/editor/ip-blocks` says when it can't.
  ([long form](docs/changelog/v1.19.0.md#trusted-proxies-none))

- **Sub-fields and link fields can be formatted text or plain text.**
  Pick it under **Editing** in the sub-field's or link field's own form.
  ([#3944](https://github.com/The-Verscienta/kiln_cms/issues/3944) · [long form](docs/changelog/v1.19.0.md#sub-field-text-format))

### Changed

- **The release image runs OTP 29.2.1 and Elixir 1.20.5, which carry upstream security fixes, on Debian packages from 2026-12-18.**
  ([long form](docs/changelog/v1.19.0.md#toolchain-otp-29-2))

- **Saving a document of any content type now writes the block event log (`document_events`), which nothing wrote before; only a site's admins can read it directly, where editors could.**
  Each save of a page, post, generated type or entry appends what it changed. A daily job deletes a document's events below its newest snapshot older than 90 days (`KILN_DOCUMENT_EVENT_RETENTION_DAYS`, `0` keeps all). One migration, an index.
  ([long form](docs/changelog/v1.19.0.md#block-events-recorded-on-save))

- **Crawler verification counts an answered reverse (PTR) lookup as the DNS resolver working.**
  With the smart 404 guard on, more unproven crawler claims can count during a partial DNS failure.
  ([#2840](https://github.com/The-Verscienta/kiln_cms/issues/2840) · [long form](docs/changelog/v1.19.0.md#crawler-resolver-health))

- **The staging scrub removes staff free text.**
  Comment bodies and task notes become a placeholder, and a content consent loses its grantor and note; the rows stay.
  ([#2976](https://github.com/The-Verscienta/kiln_cms/issues/2976) · [long form](docs/changelog/v1.19.0.md#scrub-staff-text))

- **`KilnCMS.Search.semantic_neighbours/3` is now `semantic_neighbors/3`.**
  The old name still works and warns at compile time.
  ([#2840](https://github.com/The-Verscienta/kiln_cms/issues/2840) · [long form](docs/changelog/v1.19.0.md#semantic-neighbors-rename))

- **Workflow and task mail jobs queued by a release before 1.11 are canceled instead of sent.**
  These and old form mail jobs are listed on `/editor/mail` and the site's `/editor/site-mail` as "not sent" rather than "hard bounce".
  ([#3888](https://github.com/The-Verscienta/kiln_cms/issues/3888) · [long form](docs/changelog/v1.19.0.md#legacy-notification-mail-args-removed))

- **The OpenAPI document says how to spell `custom_where` in a query string.**
  An `in` list may also be numbered: `custom_where[0][int][in][0]=10`.
  ([#4012](https://github.com/The-Verscienta/kiln_cms/issues/4012) · [long form](docs/changelog/v1.19.0.md#openapi-custom-where-spelling))

- **Search reads a record's flagged name fields in one pass instead of once per field.**
  Faster where records hold large custom fields; 1 to 3 ms slower where they are very small. Results and ranking are unchanged.
  ([#3760](https://github.com/The-Verscienta/kiln_cms/issues/3760) · [long form](docs/changelog/v1.19.0.md#search-name-fields-in-one-pass))

- **In the content editor, every text and number field of a block is reserved for the person typing in it.**
  A quote's citation, an image's alt text or an FAQ answer now shows who is in it, as the block's first field did. Fields of a block inside a column are still not reserved.
  ([#4025](https://github.com/The-Verscienta/kiln_cms/issues/4025) · [long form](docs/changelog/v1.19.0.md#block-field-locks))

- **An SFTP backup destination no longer creates a folder it can't check for.**
  When a folder in the path has a letter outside ASCII, isn't there as stored, and its parent can't be listed, every call now fails and says so, instead of making a second folder that looks the same.
  ([#3766](https://github.com/The-Verscienta/kiln_cms/issues/3766) · [long form](docs/changelog/v1.19.0.md#sftp-unlistable-parent-refused))

- **For plugin authors: `KilnCMS.Accounts.Scoping` raises when it is given something that names no site.**
  ([#3174](https://github.com/The-Verscienta/kiln_cms/issues/3174) · [long form](docs/changelog/v1.19.0.md#scoping-strict-org))

- **The content export's log line and telemetry say `type: "all"` when no type was chosen.**
  It was `nil` or an empty string; a handler matching on that needs changing.
  ([#3816](https://github.com/The-Verscienta/kiln_cms/issues/3816) · [long form](docs/changelog/v1.19.0.md#content-export-type-all))

- **A platform administrator's token or read-write key can start a plugin health check while the console shares an origin with sites.**
  The console's own button stays off there.
  ([#3863](https://github.com/The-Verscienta/kiln_cms/issues/3863) · [long form](docs/changelog/v1.19.0.md#plugin-check-shared-origin))

- **An edit after which a backup plugin can't tell where its destination writes is refused.**
  Add a new destination instead.
  ([#3864](https://github.com/The-Verscienta/kiln_cms/issues/3864) · [long form](docs/changelog/v1.19.0.md#plugin-location-untold-edit))

- **A JSON:API or GraphQL content write that loses a race to another write answers `409` / `conflict` instead of not-found.**
  The error carries the record's current version and state. A trashed record is still not-found.
  ([#4030](https://github.com/The-Verscienta/kiln_cms/issues/4030) · [long form](docs/changelog/v1.19.0.md#api-write-conflict))

- **Restoring a version brings back everything it can and lists what it left out.**
  Before, one value a field could no longer hold refused the whole restore. The API's restore answers `200` with a `left_out` list, which scripts should check.
  ([#3995](https://github.com/The-Verscienta/kiln_cms/issues/3995) · [long form](docs/changelog/v1.19.0.md#restore-leaves-out))

- **An entry with a parent or documents beneath it can no longer be changed to another type.**
  Move it to the top level, and what is beneath it out, first. Documents in the trash count.
  ([#4028](https://github.com/The-Verscienta/kiln_cms/issues/4028) · [long form](docs/changelog/v1.19.0.md#entry-type-held-by-the-tree))

- **Retention on an S3 destination removes the versions of the backups it prunes, in a bucket that keeps versions.**
  A backup the store won't delete (Object Lock, a no-delete key) is kept and named in the run's log. The guide gains a ransomware-resistant setup, not yet tested on real buckets.
  ([#3918](https://github.com/The-Verscienta/kiln_cms/issues/3918) · [long form](docs/changelog/v1.19.0.md#s3-retention-versions))

- **In the content list, a condition on a person field is chosen from a searchable list of the site's people instead of typed as an id, and its chip shows the person's name.**
  Links and saved views that name an id keep working; an id that is not one of the site's people shows as "Unknown person".
  ([#3937](https://github.com/The-Verscienta/kiln_cms/issues/3937) · [long form](docs/changelog/v1.19.0.md#person-filter-picker))

- **The security log shows more stored values as words, and every metadata key has a label.**
  A two-step sign-in requirement changed from the server console reads "the server operator"; the two-step sign-in page uses the log's wording. The CSV is unchanged.
  ([#3943](https://github.com/The-Verscienta/kiln_cms/issues/3943) · [long form](docs/changelog/v1.19.0.md#security-log-value-labels))

- **Confirming a new admin allowlist also checks your page's live connection and that the current list hasn't changed; a list that lapses is recorded; and a refused collaboration connection reloads the page.**
  Splitting a range into parts that cover the same addresses no longer needs a confirmation.
  ([#3941](https://github.com/The-Verscienta/kiln_cms/issues/3941) · [long form](docs/changelog/v1.19.0.md#admin-allowlist-confirmation))

- **The releasing guide describes how a security fix is built privately and released.**
  A fix stays in the advisory's private fork until its release and advisory are ready, then all of it goes public in one window.
  ([#3920](https://github.com/The-Verscienta/kiln_cms/issues/3920) · [long form](docs/changelog/v1.19.0.md#security-releases-guide))

- **Switching a text field from plain to formatted text converts the values already stored, and asks first if any would change.**
  A field sync that would do so needs `--allow-data-loss`; a seed or script needs `rewrite_at_most`.
  ([#3944](https://github.com/The-Verscienta/kiln_cms/issues/3944) · [long form](docs/changelog/v1.19.0.md#plain-to-formatted-converts))

### Fixed

- **A cron backup beside an empty checksum file was shown as good, although `restore.sh` refuses it.**
  History now shows it as Failed, "empty checksum sidecar", including ones already imported, and as Succeeded again once repaired. It no longer lets retention delete an older good backup.
  ([#4099](https://github.com/The-Verscienta/kiln_cms/issues/4099) · [long form](docs/changelog/v1.19.0.md#backup-empty-sidecar))

- **A form whose entries were held for another host could stay silent for good if its first alert failed.**
  The security event is now kept only together with its alert, so the next held entry tries again.
  ([#4097](https://github.com/The-Verscienta/kiln_cms/issues/4097) · [long form](docs/changelog/v1.19.0.md#wrong-host-alert-retried))

- **A wrong Cloudflare Turnstile secret of the operator's is now logged.**
  It refuses everyone who must pass the check, as before. The log then says "the provider says the secret key is wrong", and the guides no longer say that sign-ins are let through.
  ([#4016](https://github.com/The-Verscienta/kiln_cms/issues/4016) · [long form](docs/changelog/v1.19.0.md#turnstile-wrong-secret-logged))

- **Overlapping searches no longer lose their semantic results when `batch_size` is below 4.**
  The compiled batch was also the limit on query embeddings in flight, so with `batch_size: 1` only one search at a time could use them. The limit is now `embed_slots`, at least 4 by default.
  ([#4102](https://github.com/The-Verscienta/kiln_cms/issues/4102) · [long form](docs/changelog/v1.19.0.md#search-embed-slots))

- **Retention no longer records off-site backup files as pruned when their
  folder has disappeared (SFTP and WebDAV).**
  ([#4041](https://github.com/The-Verscienta/kiln_cms/issues/4041) · [long form](docs/changelog/v1.19.0.md#retention-no-longer-records-off-site-backup-files-as-pruned-when-their-folder))

- **A count of what a field type change would lose stops at its 10-minute limit.**
  The database statement could be started again, up to three more times, each with the full limit.
  ([#3881](https://github.com/The-Verscienta/kiln_cms/issues/3881) · [long form](docs/changelog/v1.19.0.md#timed-out-statement-not-resent))

- **Removing a member on Team now warns that they may stay listed under Rejected
  on the Registrations page.**
  ([#4008](https://github.com/The-Verscienta/kiln_cms/issues/4008) · [long form](docs/changelog/v1.19.0.md#removing-a-member-on-team-now-warns-that-they-may-stay-listed-under-rejected-on))

- **Crawler verification no longer holds an address as "lookup pending" when the rate limiter fails.**
  It used to stay pending for about 4 seconds.
  ([#2840](https://github.com/The-Verscienta/kiln_cms/issues/2840) · [long form](docs/changelog/v1.19.0.md#crawler-claim-release))

- **The newsletter page offers *Remove* and *Confirm* on a subscriber only to someone allowed to use them.**
  The actions themselves already refused everyone else.
  ([#2993](https://github.com/The-Verscienta/kiln_cms/issues/2993) · [long form](docs/changelog/v1.19.0.md#newsletter-subscriber-buttons))

- **Erasing an account fails, and changes nothing, when its paid memberships can't be read or canceled.**
  A refused cancellation used to go unnoticed. Accounts erased earlier are repaired.
  ([#3991](https://github.com/The-Verscienta/kiln_cms/issues/3991) · [long form](docs/changelog/v1.19.0.md#erasure-fails-closed))

- **An erased account's page in *Accounts* says it was erased instead of offering forms the server refuses.**
  The refusal for a person field also explains why someone may not be on the site.
  ([#3023](https://github.com/The-Verscienta/kiln_cms/issues/3023), [#3034](https://github.com/The-Verscienta/kiln_cms/issues/3034) · [long form](docs/changelog/v1.19.0.md#erased-account-page))

- **The hourly billing sweep logs a warning when billing is set up but its API key or webhook signing secret can't be read.**
  It used to check nothing and say nothing.
  ([#3992](https://github.com/The-Verscienta/kiln_cms/issues/3992) · [long form](docs/changelog/v1.19.0.md#billing-sweep-unreadable-credentials))

- **An old mail job canceled just as its node was lost can no longer run again and be recorded as completed.**
  It is canceled again, so the unsent mail stays listed.
  ([#3888](https://github.com/The-Verscienta/kiln_cms/issues/3888) · [long form](docs/changelog/v1.19.0.md#canceled-mail-job-stays-canceled))

- **A held video or audio upload survives a storage outage.**
  With `KILN_AV_STRIP_MODE=deferred`, one whose metadata strip failed because storage was away was deleted after 24 hours. It now waits and is tried again.
  ([#3990](https://github.com/The-Verscienta/kiln_cms/issues/3990) · [long form](docs/changelog/v1.19.0.md#held-uploads-survive-storage-outage))

- **Screen readers announce a console field's help text with the field.**
  The text was on the page, but not linked to its field.
  ([#3804](https://github.com/The-Verscienta/kiln_cms/issues/3804) · [long form](docs/changelog/v1.19.0.md#input-hints-announced))

- **Checkboxes show their help text.**
  A boolean block field's description now appears in the editor.
  ([#4022](https://github.com/The-Verscienta/kiln_cms/issues/4022) · [long form](docs/changelog/v1.19.0.md#checkbox-hints))

- **The content editor no longer scrolls sideways on a phone.**
  The inspector's tabs set a minimum width for the whole page.
  ([#3935](https://github.com/The-Verscienta/kiln_cms/issues/3935) · [long form](docs/changelog/v1.19.0.md#editor-phone-width))

- **An audio or video upload is no longer lost when local storage's public volume isn't mounted.**
  It stays held, with its private copy kept, until the volume is back. On every store, the private copy goes only once the public one reads back whole.
  ([#4020](https://github.com/The-Verscienta/kiln_cms/issues/4020) · [long form](docs/changelog/v1.19.0.md#unmounted-public-volume))

- **A direct upload keeps its token when storage fails during the copy.**
  Completing it answers `503 storage_unavailable`; repeat the same call without uploading again.
  ([#4019](https://github.com/The-Verscienta/kiln_cms/issues/4019) · [long form](docs/changelog/v1.19.0.md#direct-upload-copy-failure))

- **Nothing tags or edits a trashed media item any more.**
  API writes that carry only tags, and bulk tagging in the media library, refuse an item someone trashed meanwhile. A refused rotate or flip leaves no stray file.
  ([#3900](https://github.com/The-Verscienta/kiln_cms/issues/3900) · [long form](docs/changelog/v1.19.0.md#trashed-media-remaining-writes))

- **A paginated JSON:API request with an unnumbered list of objects no longer answers 500.**
  `custom_where[][name]=…` with `page[limit]` answers 200, and its page links work.
  ([#4011](https://github.com/The-Verscienta/kiln_cms/issues/4011) · [long form](docs/changelog/v1.19.0.md#paginated-unnumbered-object-lists))

- **In the content editor, the field you were typing in stays yours after a short connection drop.**
  It used to turn read-only. Typing right after you click into a field now always reserves it.
  ([#3978](https://github.com/The-Verscienta/kiln_cms/issues/3978) · [long form](docs/changelog/v1.19.0.md#editor-lock-after-reconnect))

- **In the content editor, a message no longer covers **Reload latest** and the other buttons of the conflict banner.**
  While such a banner shows, messages appear at the bottom of the window.
  ([#3979](https://github.com/The-Verscienta/kiln_cms/issues/3979) · [long form](docs/changelog/v1.19.0.md#editor-messages-off-banner))

- **A custom-field setting from a newer release no longer breaks its content type after a rollback.**
  An unknown width, text format, delete rule, Schema.org property, localization mode or default source acts as a safe fallback and is kept.
  ([#3890](https://github.com/The-Verscienta/kiln_cms/issues/3890) · [long form](docs/changelog/v1.19.0.md#field-settings-from-a-newer-release))

- **Renaming a custom field now also updates its dynamic type's patterns and saved views stored without a type.**
  A role or member form opened before the rename can no longer write the old name back.
  ([#3902](https://github.com/The-Verscienta/kiln_cms/issues/3902) · [long form](docs/changelog/v1.19.0.md#field-rename-carries-its-references))

- **An entry of an admin-defined type can no longer be placed under an entry of another type.**
  Entries already placed that way stay where they are.
  ([#3891](https://github.com/The-Verscienta/kiln_cms/issues/3891) · [long form](docs/changelog/v1.19.0.md#entry-parent-of-its-own-type))

- **A backup re-send no longer drops the record that retention deleted a file.**
  History could show a deleted off-site copy as present when retention ran during the re-send.
  ([#3448](https://github.com/The-Verscienta/kiln_cms/issues/3448) · [long form](docs/changelog/v1.19.0.md#resend-keeps-pruned-marks))

- **Crawler verification: a DNS lookup that runs out of time always ends the same way, and a failing rate limiter is logged.**
  ([#4013](https://github.com/The-Verscienta/kiln_cms/issues/4013) · [long form](docs/changelog/v1.19.0.md#crawler-lookup-deadline))

- **A re-fire sweep that outlasts its 6-hour wait gets a second CDN purge.**
  Pages rendered again after the first purge no longer wait for their cached copy to expire.
  ([#3933](https://github.com/The-Verscienta/kiln_cms/issues/3933) · [long form](docs/changelog/v1.19.0.md#sweep-follow-up-purge))

- **Restoring a content type that is not in the trash is refused instead of reported as restored.**
  The guides now say when a file trashed before it was processed gets its variants or metadata strip.
  ([#3901](https://github.com/The-Verscienta/kiln_cms/issues/3901) · [long form](docs/changelog/v1.19.0.md#type-restore-still-trashed))

- **Rotating the signing secret of a Slack-format webhook endpoint is refused in code too, not only hidden on the page.**
  A build compiled with `strict_tenancy: false` is now documented as single-site only; releases are strict.
  ([#3807](https://github.com/The-Verscienta/kiln_cms/issues/3807) · [long form](docs/changelog/v1.19.0.md#slack-endpoint-rotation-refused))

- **On the Webhooks page, each Redeliver button names its delivery, and endpoints that show the same masked URL are told apart by a short id.**
  ([#3788](https://github.com/The-Verscienta/kiln_cms/issues/3788) · [long form](docs/changelog/v1.19.0.md#webhook-buttons-name-their-delivery))

- **Console error messages name the refused field by its translated label on every page that uses the shared message.**
  ([#3865](https://github.com/The-Verscienta/kiln_cms/issues/3865) · [long form](docs/changelog/v1.19.0.md#console-errors-name-the-field))

- **Renaming a custom field now also updates other fields' formulas, copied defaults and reference selections.**
  A content type or field form opened before the rename can no longer write back an old name that the rename has moved.
  ([#4027](https://github.com/The-Verscienta/kiln_cms/issues/4027) · [long form](docs/changelog/v1.19.0.md#field-rename-carries-other-fields))

- **Uploads no longer disappear behind an unmounted media volume, and a wrong bucket setting no longer deletes held uploads.**
  Kiln now marks its media volumes and private bucket, and refuses to store files while a marked volume is away.
  ([#4024](https://github.com/The-Verscienta/kiln_cms/issues/4024) · [#4021](https://github.com/The-Verscienta/kiln_cms/issues/4021) · [long form](docs/changelog/v1.19.0.md#media-storage-markers))

- **The form builder's Embed tab says what an inactive form's embed really shows.**
  ([#3984](https://github.com/The-Verscienta/kiln_cms/issues/3984) · [long form](docs/changelog/v1.19.0.md#embed-tab-inactive-form))

- **The IndexNow page says when a refused batch was dropped.**
  ([#3986](https://github.com/The-Verscienta/kiln_cms/issues/3986) · [long form](docs/changelog/v1.19.0.md#indexnow-dropped-batch))

- **In the content editor, Reload latest also takes away the message that came with the conflict.**
  ([#4025](https://github.com/The-Verscienta/kiln_cms/issues/4025) · [long form](docs/changelog/v1.19.0.md#reload-latest-clears-message))

- **A failed account erasure names the step, quotes no data, and always returns an error.**
  The Accounts page and the log show the step and the kind of error.
  ([#4018](https://github.com/The-Verscienta/kiln_cms/issues/4018) · [long form](docs/changelog/v1.19.0.md#erasure-names-the-failed-step))

- **Dragging a block, menu item or list row no longer fails when the page updates mid-drag.**
  Before, a drag started right after typing in a field could do nothing, and an autosave could put the item back.
  ([#4036](https://github.com/The-Verscienta/kiln_cms/issues/4036) · [long form](docs/changelog/v1.19.0.md#drag-survives-page-updates))

- **The nightly trash purge and untitled-draft sweep leave alone a record that changed while they ran.**
  One restored and trashed again could be deleted for good at once, and a draft just edited or published could be trashed.
  ([#3132](https://github.com/The-Verscienta/kiln_cms/issues/3132) · [long form](docs/changelog/v1.19.0.md#nightly-delete-races))

- **An accepted invitation says when its custom role was not applied.**
  The accept page tells the person and the security log records it.
  ([#3180](https://github.com/The-Verscienta/kiln_cms/issues/3180) · [long form](docs/changelog/v1.19.0.md#invitation-custom-role-not-applied))

- **Accounts the seed script adds to an instance that already has an admin are recorded, and a new admin raises an alert.**
  ([#3320](https://github.com/The-Verscienta/kiln_cms/issues/3320) · [long form](docs/changelog/v1.19.0.md#seeded-accounts-audited))

- **A changed SFTP host key stops retention even when it couldn't be recorded.**
  The server that met it remembers it and records it before it next prunes an SFTP destination.
  ([#3767](https://github.com/The-Verscienta/kiln_cms/issues/3767) · [long form](docs/changelog/v1.19.0.md#sftp-refusal-kept-until-recorded))

- **The security log names the host key an SFTP destination's Test verified.**
  ([#3768](https://github.com/The-Verscienta/kiln_cms/issues/3768) · [long form](docs/changelog/v1.19.0.md#sftp-test-event-fingerprint))

- **A backup plugin that blocks while saying where it writes no longer holds up backups or the Destinations page.**
  It gets one second. Without an answer, retention skips that destination and a save that needs it is refused.
  ([#3864](https://github.com/The-Verscienta/kiln_cms/issues/3864) · [long form](docs/changelog/v1.19.0.md#plugin-location-deadline))

- **`mix kiln.plugins.doctor` reports a plugin callback that blocks or crashes instead of hanging.**
  Each is one line, and every other check still runs.
  ([#3854](https://github.com/The-Verscienta/kiln_cms/issues/3854) · [long form](docs/changelog/v1.19.0.md#plugins-doctor-deadlines))

- **`POST /api/security/plugin-health/check` answers `503` when the server couldn't start a check.**
  It used to say a check was running.
  ([#3863](https://github.com/The-Verscienta/kiln_cms/issues/3863) · [long form](docs/changelog/v1.19.0.md#plugin-check-busy))

- **Workflow and task mail for a site other than the default one links to that site's console.**
  Its links opened the default site's console, where the document isn't. The default site's links are unchanged.
  ([long form](docs/changelog/v1.19.0.md#site-mail-links))

- **A page or setting read just after a save is cached the first time.**
  The node that made the save cleared its cache twice, and the second clear threw away what had just been read.
  ([#3695](https://github.com/The-Verscienta/kiln_cms/issues/3695) · [long form](docs/changelog/v1.19.0.md#own-cache-bust))

- **Refused payment webhooks are logged when the billing keys can't be read, and Disconnect is offered then.**
  ([#4035](https://github.com/The-Verscienta/kiln_cms/issues/4035) · [long form](docs/changelog/v1.19.0.md#billing-webhook-unreadable-keys))

- **Restoring a version no longer drops unsaved text and settings.**
  Waiting text is saved to the history first. If the version would change settings while yours are unsaved, the editor asks you to save them.
  ([#3969](https://github.com/The-Verscienta/kiln_cms/issues/3969) · [long form](docs/changelog/v1.19.0.md#restore-keeps-unsaved))

- **Renaming a custom field no longer costs an editor access to it when their field grants are set on the account.**
  This affected members of several sites, fields of any site but the default one, and pages open during the rename.
  ([#3903](https://github.com/The-Verscienta/kiln_cms/issues/3903) · [long form](docs/changelog/v1.19.0.md#rename-copies-account-grants))

- **A refused choice in a reference field says why, under the field.**
  ([#4033](https://github.com/The-Verscienta/kiln_cms/issues/4033) · [#4044](https://github.com/The-Verscienta/kiln_cms/issues/4044) · [long form](docs/changelog/v1.19.0.md#refused-choice-says-why))

- **A backup destination plugin that blocks or crashes no longer holds up a backup, a save or the Destinations tab.**
  Until it answers, nothing on its destinations is deleted, and it never reads as "nothing to prune".
  ([#4043](https://github.com/The-Verscienta/kiln_cms/issues/4043) · [long form](docs/changelog/v1.19.0.md#plugin-callbacks-deadline))

- **A WebDAV destination no longer creates a second folder that looks like the first.**
  When a folder with an accented letter isn't found and the server won't list its parent, Kiln stops and says so.
  ([#4040](https://github.com/The-Verscienta/kiln_cms/issues/4040) · [long form](docs/changelog/v1.19.0.md#webdav-unlisted-folder))

- **After a rollback, a value only the newer release knows no longer breaks form entries, deliveries, analytics, branding or accounts.**
  Eleven columns load such a value. Entries and deliveries whose status is unknown are held. Roles, audiences and content states have their own entry below.
  ([#3508](https://github.com/The-Verscienta/kiln_cms/issues/3508) · [long form](docs/changelog/v1.19.0.md#background-job-values-from-a-newer-release))

- **The GraphQL fragments `GET /api/schema` generates for custom fields now run under the server's complexity limit.**
  Ten simple fields, a list, a group and a flexible field fit in one query. A larger type splits its query.
  ([#3346](https://github.com/The-Verscienta/kiln_cms/issues/3346) · [long form](docs/changelog/v1.19.0.md#generated-graphql-fragment-cost))

- **The generated Swift and Kotlin models no longer fail on a response with an image, reference or nested flexible field inside a flexible item.**
  ([#3346](https://github.com/The-Verscienta/kiln_cms/issues/3346) · [long form](docs/changelog/v1.19.0.md#generated-models-unread-values))

- **After a rollback, a value only the newer release knows no longer breaks billing events, idempotency keys, releases or content with an expiry action.**
  Nothing is charged, granted, run again, published or deleted because of one.
  ([#3508](https://github.com/The-Verscienta/kiln_cms/issues/3508) · [long form](docs/changelog/v1.19.0.md#billing-release-and-expiry-values-from-a-newer-release))

- **An `Idempotency-Key` no longer lets racing retries run a write twice.**
  A key used again after its 24 hours runs the write once, not on every retry until the hourly cleanup.
  ([#3508](https://github.com/The-Verscienta/kiln_cms/issues/3508) · [long form](docs/changelog/v1.19.0.md#idempotency-key-racing-retries))

- **The editor's expiry badge says whether content will be unpublished, archived or only flagged.**
  ([#3508](https://github.com/The-Verscienta/kiln_cms/issues/3508) · [long form](docs/changelog/v1.19.0.md#expiry-badge-names-the-action))

- **The nightly prune of the fediverse delivery log deletes rows older than 30 days.**
  It had deleted nothing.
  ([#4057](https://github.com/The-Verscienta/kiln_cms/issues/4057) · [long form](docs/changelog/v1.19.0.md#federation-delivery-prune))

- **The nightly app icon re-check runs and stores its result.**
  Every run had been refused.
  ([#4058](https://github.com/The-Verscienta/kiln_cms/issues/4058) · [long form](docs/changelog/v1.19.0.md#app-icon-recheck))

- **After a rollback, a role, audience, membership status or content state only the newer release knows no longer breaks accounts or content.**
  Such a value gives no access and publishes nothing. This completes the work: every such column now loads an unknown value.
  ([#3508](https://github.com/The-Verscienta/kiln_cms/issues/3508) · [long form](docs/changelog/v1.19.0.md#roles-audiences-and-states-from-a-newer-release))

- **A file, membership tier or newsletter segment on an audience you removed from the configuration no longer breaks the pages that list it.**
  Only staff can open the file, the tier grants nothing and is no longer sold, and the segment gets public posts only.
  ([#3508](https://github.com/The-Verscienta/kiln_cms/issues/3508) · [long form](docs/changelog/v1.19.0.md#removed-audience-files-tiers-segments))

- **Mail through an SMTP relay that leaves out TLS 1.3's middlebox-compatibility message no longer fails with `tls_failed`.**
  Exim built with GnuTLS, the stock Debian and Ubuntu package, is one. It applies to the operator's relay and to a site's own.
  ([#4053](https://github.com/The-Verscienta/kiln_cms/issues/4053) · [long form](docs/changelog/v1.19.0.md#smtp-relay-middlebox))

- **A retention pass on an SFTP destination looks up a path with accented folder names once, not for every file.**
  A folder renamed during the pass is found again, and a missing folder never reads as "nothing to prune".
  ([#3765](https://github.com/The-Verscienta/kiln_cms/issues/3765) · [long form](docs/changelog/v1.19.0.md#sftp-retention-one-lookup))

- **A form whose delete was interrupted opens again when a second delete doesn't go through either, and a failed deletion no longer says a backup is kept when none is.**
  Kiln also refuses the request when it can't read which operations are already waiting.
  ([#3852](https://github.com/The-Verscienta/kiln_cms/issues/3852) · [long form](docs/changelog/v1.19.0.md#pre-operation-backup-edge-cases))

- **An MCP content tool that loses a race to another write says so instead of "could not be found".**
  Nothing was written: read the record again and retry. A trashed record is still not found.
  ([#4070](https://github.com/The-Verscienta/kiln_cms/issues/4070) · [long form](docs/changelog/v1.19.0.md#mcp-write-conflict))

- **The API key form keeps what you entered.**
  Changing **Access** could reset the other fields, including **Acts as** and **Allowed networks**, before the key was created. Check that keys you meant to limit show their networks at `/editor/api-keys`.
  ([#3942](https://github.com/The-Verscienta/kiln_cms/issues/3942) · [long form](docs/changelog/v1.19.0.md#api-key-form-keeps-fields))

- **Old "Retraction not delivered" notices no longer hold the full webhook URL.**
  Upgrading masks the URL in notices stored before v1.10.0. Read the upgrade note first.
  ([#2795](https://github.com/The-Verscienta/kiln_cms/issues/2795) · [long form](docs/changelog/v1.19.0.md#old-retraction-notices-masked))

- **Text you type while Kiln can't check your access is kept, and sent again afterwards.**
  If it can't be, the page says that it was lost. A click, such as **Save** or **Publish**, is never repeated. Settings that save as you change them go back, and the page says so.
  ([long form](docs/changelog/v1.19.0.md#typed-text-kept-while-held))

- **Formatted text keeps characters written as HTML codes, such as `&copy;`, and no longer fails to save on some text with `<?`.**
  Characters already lost can't be brought back.
  ([#3944](https://github.com/The-Verscienta/kiln_cms/issues/3944) · [long form](docs/changelog/v1.19.0.md#formatted-text-characters))

- **Building the release image and `mix setup` can download the Tailwind binary
  again.**
  ([#4106](https://github.com/The-Verscienta/kiln_cms/issues/4106) · [long form](docs/changelog/v1.19.0.md#building-the-release-image-and-mix-setup-can-download-the-tailwind-binary-again))

### Security

- **`mint`, the HTTP client under Req and Finch, moves to 1.12.2.** A server Kiln connects to could make it spend CPU on an oversized `content-length`.
  ([GHSA-342q-p7p7-qqcm](https://github.com/elixir-mint/mint/security/advisories/GHSA-342q-p7p7-qqcm) · [long form](docs/changelog/v1.19.0.md#mint-1-12-2))

- **A filter that named one key of `custom_fields` could reveal the values of private custom fields without signing in.**
  Affects 1.6.0 up to 1.18.x.
  ([GHSA-chcv-6q5p-6889](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-chcv-6q5p-6889) · [long form](docs/changelog/v1.19.0.md#custom-fields-key-filter))

- **Content restricted to an audience became public when the audience had been removed from the configuration and an editor then saved the content.**
  Affects 0.5.0 up to 1.18.x. If you ever removed an audience, check the content edited since.
  ([GHSA-6qvw-4jpp-34jx](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-6qvw-4jpp-34jx) · [long form](docs/changelog/v1.19.0.md#removed-audience-kept))

- **Search could confirm a guessed value of a private custom field, when another type used the same field name for a field that counts as a name in search.**
  Affects 1.6.0 up to 1.18.x, on sites with several content types made in the console.
  ([GHSA-fvpq-6q9p-2v6v](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-fvpq-6q9p-2v6v) · [long form](docs/changelog/v1.19.0.md#search-private-field-other-type))

- **Behind some proxies, a visitor could choose the address Kiln saw for them, and with it pass the admin allowlist or an API key's allowed networks, or avoid a block or rate limit.**
  Affects 1.0.0 up to 1.18.x, where `TRUSTED_PROXIES` is set and the proxy passes on other forwarding headers it receives. Read the upgrade note first.
  ([GHSA-29q9-j337-frrv](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-29q9-j337-frrv) · [long form](docs/changelog/v1.19.0.md#one-client-address-header))

- **Formatted custom fields could store unsafe markup that wasn't cleaned, because it was malformed or reached the field another way than a save.**
  Affects 1.7.0 up to 1.18.x. Stored values are cleaned after the upgrade; read the upgrade note.
  ([GHSA-74fp-cxwp-pwxp](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-74fp-cxwp-pwxp) · [long form](docs/changelog/v1.19.0.md#formatted-text-malformed-markup))

- **Switching a custom field from plain to formatted text left the values already stored in it as typed, unsafe markup included.**
  Affects 1.7.0 up to 1.18.x.
  ([GHSA-6xjw-p9gq-fjwc](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-6xjw-p9gq-fjwc) · [long form](docs/changelog/v1.19.0.md#formatted-text-switch-uncleaned))

- **Someone who could write to the database could take or replace the generated content-signing key, and sign content as the site.**
  Affects 1.7.0 up to 1.18.x, on sites that don't mount their signing key. Read the upgrade note first.
  ([GHSA-x54g-x743-5vg4](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-x54g-x743-5vg4) · [long form](docs/changelog/v1.19.0.md#stored-signing-key-replaced))

- **The provenance endpoints signed published content on request when it had no manifest, so content altered in the database could be reported as verified.**
  Affects 1.7.0 up to 1.18.x. It took write access to the database.
  ([GHSA-p7r3-v7w8-vxj5](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-p7r3-v7w8-vxj5) · [long form](docs/changelog/v1.19.0.md#provenance-signed-on-request))

- **A GraphQL subscription could carry a filter of any size, which the server ran again for every change.**
  Affects 0.5.0 up to 1.18.x.
  ([GHSA-p954-wf74-pmv2](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-p954-wf74-pmv2) · [long form](docs/changelog/v1.19.0.md#subscription-filter-limits))

- **Filters on built-in columns had no limit in GraphQL lists and mutations or in JSON:API, so one request could keep the database busy.**
  Affects 0.5.0 up to 1.18.x.
  ([GHSA-7p64-gp4f-959j](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-7p64-gp4f-959j) · [long form](docs/changelog/v1.19.0.md#list-filter-limits))

- **A GraphQL query could cost more than its price, by using one response key for different fields or arguments.**
  Affects 0.5.0 up to 1.18.x.
  ([GHSA-536v-7x76-c88x](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-536v-7x76-c88x) · [long form](docs/changelog/v1.19.0.md#one-field-per-key))

- **Content you unpublished or restricted could stay visible for up to an hour inside pages that embed it.**
  Affects 0.5.0 up to 1.18.x, on installations that run more than one node.
  ([GHSA-4pxm-w6f8-4mvx](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-4pxm-w6f8-4mvx) · [long form](docs/changelog/v1.19.0.md#withdrawn-fragment-other-nodes))

- **The public copy of a media file you restricted to an audience could stay at its old address, if storage refused the delete.**
  Affects 0.5.0 up to 1.18.x. Files restricted before the upgrade aren't checked again: read the upgrade note.
  ([GHSA-p7v4-p62m-jrm7](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-p7v4-p62m-jrm7) · [long form](docs/changelog/v1.19.0.md#restricted-media-public-copy))

- **When an outbound request failed, Kiln could store and log part of its address, a header or the server's answer, and with it a webhook URL's secret or an API key.**
  Affects 1.0.0 up to 1.18.x. Read the upgrade note first: it can't be undone, and some credentials may need replacing.
  ([GHSA-mwmr-93wq-mg5q](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-mwmr-93wq-mg5q) · [long form](docs/changelog/v1.19.0.md#fetch-error-detail))

- **When someone's membership of a site couldn't be read, Kiln could treat them by the role of their account, which can allow more.**
  Affects 1.0.0 up to 1.18.x. API clients: read the upgrade note.
  ([GHSA-9xrq-fwmr-8vgp](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-9xrq-fwmr-8vgp) · [long form](docs/changelog/v1.19.0.md#unreadable-membership))

- **The `/account` page on a site's address listed the member's registrations on other sites, where a script added by that site's admin could read them.**
  Affects 1.9.0 up to 1.18.x, on installations with more than one site.
  ([GHSA-h6r4-vq39-762m](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-h6r4-vq39-762m) · [long form](docs/changelog/v1.19.0.md#account-registrations-other-sites))

- **A public custom field that copies another field as its default kept copying it after that field was made private.**
  Affects 1.9.0 up to 1.18.x. Kiln doesn't correct values already copied: read the upgrade note.
  ([GHSA-88p4-4pw6-2m6r](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-88p4-4pw6-2m6r) · [long form](docs/changelog/v1.19.0.md#private-default-copies))

- **Anyone could use a form's automatic reply to send their own text to someone else's address.**
  Affects 0.5.0 up to 1.18.x, on forms whose confirmation email repeats answers. Check your templates: read the upgrade note.
  ([GHSA-hxx8-6q4w-p87h](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-hxx8-6q4w-p87h) · [long form](docs/changelog/v1.19.0.md#autoresponder-typed-text))

- **Someone whose custom role was deleted could keep its permissions on a page that was already open, until they reloaded it.**
  Affects 0.5.0 up to 1.18.x.
  ([GHSA-c9xh-557c-qrf6](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-c9xh-557c-qrf6) · [long form](docs/changelog/v1.19.0.md#deleted-role-open-pages))

- **On a server with no proxy set up, smart 404 blocking skipped some requests, so a scanner could avoid it.**
  Affects 1.9.0 up to 1.18.x, with `KILN_SCANNER_BLOCKING` on. Set `TRUSTED_PROXIES=none` if there is no proxy.
  ([GHSA-4pw3-6hr4-j73q](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-4pw3-6hr4-j73q) · [long form](docs/changelog/v1.19.0.md#scanner-blocking-forwarded-requests))

- **Over `/mcp`, a page of content links could show someone below editor that links to unpublished content exist.**
  Affects 1.12.0 up to 1.18.x.
  ([long form](docs/changelog/v1.19.0.md#links-page-readable-only))

- **A release image isn't published while its dependency audit fails, and the audit runs every night.**
  It covers every Mix and npm lockfile; npm install scripts are off, and every GitHub Action is pinned to a commit.
  ([#3908](https://github.com/The-Verscienta/kiln_cms/issues/3908) · [#3910](https://github.com/The-Verscienta/kiln_cms/issues/3910) · [#3911](https://github.com/The-Verscienta/kiln_cms/issues/3911) · [long form](docs/changelog/v1.19.0.md#dependency-audit-release-gate))

- **`ash` 3.42.1 → 3.43.0 and `ash_json_api` 1.8.0 → 1.9.0 fix seven upstream advisories (one high).**
  Array parameters are now written `tag_ids[]` in the OpenAPI document, as requests already spell them. No migration and no new setting.
  ([long form](docs/changelog/v1.19.0.md#ash-3-43-advisories))

## [1.18.1] - 2026-12-23

Long form: [docs/changelog/v1.18.1.md](docs/changelog/v1.18.1.md) —
the 1.18.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

Fixes eight of the 1.18.0 known issues and two security advisories. It is not a fixes-only patch: it adds settings, four expand-only migrations and one breaking change, so read the next two sections before you upgrade. What's new in 1.18, and which known issues are now fixed: [docs/whats-new/v1.18.md](docs/whats-new/v1.18.md).

### Upgrade notes

- **`GET /api/visual-editing/:type/:slug` without `?locale=` now answers `200` when a slug's only readable variant is in another language than the default; it was a `404`. Send `?locale=`, or compare the response's `locale` with the page's language.**
  Several variants and no default is `404` `ambiguous_locale` (was `not_found`); a database outage is `503` (was `404`). No migration.
  ([#3987](https://github.com/The-Verscienta/kiln_cms/pull/3987), closes [#3886](https://github.com/The-Verscienta/kiln_cms/issues/3886) · [long form](docs/changelog/v1.18.1.md#visual-editing-locale-answers))

- **Billing: the first reconcile runs after the upgrade can grant access to members who paid but whose event was lost, and cancel checkouts that expired; alerts that rely on an hourly 404 warning go quiet.**
  One migration adds three nullable columns; rolling back is safe but doesn't undo changes already applied.
  ([#3878](https://github.com/The-Verscienta/kiln_cms/issues/3878) · [long form](docs/changelog/v1.18.1.md#billing-reconcile-rotation-upgrade))

- **Don't change a custom field's type until every server runs this release: an older one changes the type without converting the values.**
  Seeds and scripts that change a type can now be refused. No migration; rolling back is safe but doesn't undo a conversion.
  ([#3881](https://github.com/The-Verscienta/kiln_cms/issues/3881) · [long form](docs/changelog/v1.18.1.md#field-type-change-upgrade))

- **A deployment that sets its own Oban `queues:` list must add `media_maintenance: 1`, or media interrupted by a storage outage is never retried. For audio and video uploaded during an outage before this upgrade, run `mix kiln.media.reprocess_av` once per site.**
  Two expand-only migrations. New setting `KILN_MEDIA_DERIVE_SWEEP_CRON` (`35 * * * *`; `false` turns the sweep off). Rolling back is safe.
  ([#3295](https://github.com/The-Verscienta/kiln_cms/issues/3295) · [long form](docs/changelog/v1.18.1.md#media-outage-recovery-upgrade))

- **Sign-ups on a site are now viewers of that site only, and the default site's approval no longer covers them: turn approval on for each site that wants it before you upgrade. Go through 1.18.0 first, or don't roll.**
  To make a sign-up an editor, use Team: the Editor platform role does nothing for them. Removed people can return through a site's own single sign-on. One expand-only migration.
  ([#4004](https://github.com/The-Verscienta/kiln_cms/pull/4004) · [long form](docs/changelog/v1.18.1.md#sign-up-site-upgrade))

- **With the operator's single sign-on on, someone partway through a sign-in while you deploy may have to start it again: the sign-in now uses PKCE, and one begun on the old release can't finish on the new one, or the reverse.**
  Nothing to set at the provider; one that doesn't support PKCE ignores it. No migration; rolling back is safe.
  ([#3988](https://github.com/The-Verscienta/kiln_cms/pull/3988) · [long form](docs/changelog/v1.18.1.md#operator-sso-pkce-upgrade))

- **At the first start after the upgrade, accounts that were removed from every site lose the audiences still stored on them. Default-site memberships an earlier release gave such accounts are not undone: check for them.**
  In the security log they are a `role_granted` with `via: legacy_carry` after a `role_revoked`. No migration.
  ([long form](docs/changelog/v1.18.1.md#leftover-audiences-upgrade))

### Breaking

- **`update_field_definition` refuses a type change that would remove stored values, or rewrite them for good, unless `remove_at_most` and `rewrite_at_most` allow it.**
  This affects seeds, scripts and overlay code. A change that loses nothing needs neither argument.
  ([#3881](https://github.com/The-Verscienta/kiln_cms/issues/3881) · [long form](docs/changelog/v1.18.1.md#field-type-change-refused))

### Known issues

- **An audio or video upload can be deleted when storage is away while its metadata is being stripped.**
  Keep the original until the item is ready, and upload it again if it disappears.
  ([#3990](https://github.com/The-Verscienta/kiln_cms/issues/3990) · [long form](docs/changelog/v1.18.1.md#av-upload-deleted-in-outage))

- **Erasing an account can report success although ending its paid memberships failed.**
  Check the person's memberships after an erasure on a site that sells them.
  ([#3991](https://github.com/The-Verscienta/kiln_cms/issues/3991) · [long form](docs/changelog/v1.18.1.md#erasure-memberships-failure))

- **The hourly billing check does nothing, and doesn't say so, when the stored billing key can't be read.**
  After changing `SECRET_KEY_BASE` or a key file, check that billing still works.
  ([#3992](https://github.com/The-Verscienta/kiln_cms/issues/3992) · [long form](docs/changelog/v1.18.1.md#billing-sweep-unreadable-key))

- **For an inactive form with a closed message, the form builder's Embed tab says the embed shows "Form not found"; it shows the closed message.**
  Only the tab's text is wrong.
  ([#3984](https://github.com/The-Verscienta/kiln_cms/issues/3984) · [long form](docs/changelog/v1.18.1.md#embed-tab-closed-form))

- **When IndexNow refuses a batch of URLs for good, its page shows Failed but not that the URLs were dropped.**
  They are not sent again until their pages change.
  ([#3986](https://github.com/The-Verscienta/kiln_cms/issues/3986) · [long form](docs/changelog/v1.18.1.md#indexnow-refused-batch))

- **In the content editor, a connection drop of a second or so can leave the field you were typing in read-only.**
  ([#3978](https://github.com/The-Verscienta/kiln_cms/issues/3978) · [long form](docs/changelog/v1.18.0.md#in-the-content-editor-a-connection-drop-of-a-second-or-so-can-leave-the-field))

- **In the content editor, a message can cover the conflict banner's Reload latest button.**
  ([#3979](https://github.com/The-Verscienta/kiln_cms/issues/3979) · [long form](docs/changelog/v1.18.0.md#in-the-content-editor-a-message-can-cover-the-conflict-banners-reload-latest))

- **Restoring an earlier version in the content editor drops unsaved Settings and unsaved text without a warning.**
  ([#3969](https://github.com/The-Verscienta/kiln_cms/issues/3969) · [long form](docs/changelog/v1.18.0.md#restoring-an-earlier-version-in-the-content-editor-drops-unsaved-settings-and))

### Added

- **`mix kiln.media.reprocess_av` (on a release, `KilnCMS.Release.reprocess_av/1` through `rpc`) processes again every audio or video item with no duration and every public video with no poster.**
  For items from before this release, and after installing ffmpeg.
  ([#3295](https://github.com/The-Verscienta/kiln_cms/issues/3295) · [long form](docs/changelog/v1.18.1.md#media-reprocess-av))

- **`OIDC_LABEL` names the operator's single sign-on provider on the sign-in button: "Sign in with *label*". Without it the button now reads "Sign in with single sign-on", not "Sign in with Sso".**
  ([#3988](https://github.com/The-Verscienta/kiln_cms/pull/3988) · [long form](docs/changelog/v1.18.1.md#operator-sso-label))

- **`OIDC_ID_TOKEN_ALG=ML-DSA-65` makes the operator's single sign-on expect ID tokens signed with the post-quantum ML-DSA-65 (RFC 9964) instead of `RS256`, which stays the default.**
  One algorithm at a time, so switch Kiln and the provider together, and switch both back before rolling back. No migration.
  ([#4003](https://github.com/The-Verscienta/kiln_cms/pull/4003) · [long form](docs/changelog/v1.18.1.md#operator-sso-ml-dsa-65))

### Changed

- **Everyone who signs up with a password gets a membership on the site they signed up on, and an existing account that a site's own single sign-on admits joins that site.**
  A site admin's invitation can raise someone who signed up by themselves; the security log has a new event, *Signed up on this site*.
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [#4004](https://github.com/The-Verscienta/kiln_cms/pull/4004) · [long form](docs/changelog/v1.18.1.md#sign-up-site))

- **Opening a console page while signed out now brings you back to that page, query string included, after you sign in, whichever way you sign in; it used to land on the overview.**
  Used once, only for an address on the same site, and the page still decides who may open it. Public pages set no cookie for it.
  ([#3988](https://github.com/The-Verscienta/kiln_cms/pull/3988) · [long form](docs/changelog/v1.18.1.md#sign-in-returns))

### Fixed

- **The Presentation console opens a slug that exists in only one language, and asks for `?locale=` when you can read several, instead of opening only the default locale's. A second site's own content types open there too.**
  Add `?locale=` to bookmarks and to links your front end builds. A database outage no longer reads as "No such content to edit."
  ([#3987](https://github.com/The-Verscienta/kiln_cms/pull/3987), closes [#3886](https://github.com/The-Verscienta/kiln_cms/issues/3886) · [long form](docs/changelog/v1.18.1.md#presentation-only-variant))

- **Renaming an inactive form that has a closed message now warns that links and embeds using the old address no longer work, as it does for an active form; it said only "Saved.".**
  ([#3983](https://github.com/The-Verscienta/kiln_cms/pull/3983), closes [#3894](https://github.com/The-Verscienta/kiln_cms/issues/3894) · [long form](docs/changelog/v1.18.1.md#closed-form-rename-warning))

- **The IndexNow page's Dropped count now gives both reasons a URL is dropped: it waited more than a week, or its host is no longer the site's.**
  ([#3985](https://github.com/The-Verscienta/kiln_cms/pull/3985), closes [#3895](https://github.com/The-Verscienta/kiln_cms/issues/3895) · [long form](docs/changelog/v1.18.1.md#indexnow-dropped-reasons))

- **An API filter on a plugin field whose type's `graphql_kind/1` or `cast/2` raises is refused with a message naming the field, instead of failing with a server error.**
  `null`, `contains`, `starts_with`, `ilike` and sorting still work; the log names a plugin whose `graphql_kind/1` fails.
  ([#3884](https://github.com/The-Verscienta/kiln_cms/issues/3884) · [long form](docs/changelog/v1.18.1.md#plugin-field-kind-fails))

- **What a built-in custom field type says about a value it refuses is now in French or Spanish for editors who use the console in that language, and a limit of 1 reads "at most 1 item".**
  An API whose request locale is not English gets the translated text too; match on `code`, not on `detail`.
  ([#3882](https://github.com/The-Verscienta/kiln_cms/issues/3882) · [long form](docs/changelog/v1.18.1.md#field-refusals-translated))

- **Billing: memberships the provider can't help with no longer keep the rest from being reconciled, and paid memberships left `incomplete` or without a period end are now checked too.**
  ([#3878](https://github.com/The-Verscienta/kiln_cms/issues/3878) · [long form](docs/changelog/v1.18.1.md#billing-reconcile-rotation))

- **Changing a custom field's type now converts the values already stored, at every depth, and asks before it removes any or changes them for good.**
  Field imports do the same, and need the data-loss flag only when something would be lost.
  ([#3881](https://github.com/The-Verscienta/kiln_cms/issues/3881) · [long form](docs/changelog/v1.18.1.md#field-type-change-converts))

- **A media item's stored files are kept in step with the item when its audience changes, or it is purged, while a background job is still working on it.**
  An audience change on an upload that is still being processed is refused; try again once it is ready.
  ([long form](docs/changelog/v1.18.1.md#media-files-follow-row))

- **Posters, durations and image variants that a storage outage interrupted are now made once storage is back. Before, the job gave up after about a minute, and an audio or video file had to be uploaded again.**
  An hourly sweep retries each item for at least 32 days, then logs one error that names it.
  ([#3295](https://github.com/The-Verscienta/kiln_cms/issues/3295) · [long form](docs/changelog/v1.18.1.md#media-outage-recovery))

### Security

- **A still image from a video could stay public after the video was limited to an audience, when that happened while the video was still being processed.**
  Affects 1.18.0 and earlier. Check videos you limited before the upgrade.
  ([GHSA-5jwh-j265-xrf8](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-5jwh-j265-xrf8) · [#4000](https://github.com/The-Verscienta/kiln_cms/pull/4000) · [long form](docs/changelog/v1.18.1.md#video-still-stayed-public))

- **Removing a reader's last site membership could give them gated content on the default site after the next start.**
  Affects 1.0.0 up to 1.18.0.
  ([GHSA-h454-j724-5vf7](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-h454-j724-5vf7) · [long form](docs/changelog/v1.18.1.md#last-removal-audiences))

- **`plug` moves to 1.21.0, which keeps uploaded files in a private temporary
  directory: before, another user account on the same machine could read an
  upload while the request ran (EEF-CVE-2026-155471, low). The release image,
  where Kiln is alone in its container, was not exposed.**
  ([#4005](https://github.com/The-Verscienta/kiln_cms/issues/4005) · [long form](docs/changelog/v1.18.1.md#plug-moves-to-1210-which-keeps-uploaded-files-in-a-private-temporary-directory))

- **The operator's OpenID Connect sign-in (`OIDC_*`) sends PKCE (`S256`) beside `state` and `nonce`, as a site's own provider already did.**
  Nothing to configure.
  ([#3988](https://github.com/The-Verscienta/kiln_cms/pull/3988) · [long form](docs/changelog/v1.18.1.md#operator-sso-pkce))

- **The astro-blog example forces `domutils` 4.1 for six advisories, two of them
  high: slowdowns and crashes on deeply nested documents.**
  ([#4006](https://github.com/The-Verscienta/kiln_cms/issues/4006) · [long form](docs/changelog/v1.18.1.md#the-astro-blog-example-forces-domutils-41-for-six-advisories-two-of-them-high))

## [1.18.0] - 2026-12-21

Long form: [docs/changelog/v1.18.0.md](docs/changelog/v1.18.0.md) —
the 1.18.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.18.md](docs/whats-new/v1.18.md).

### Upgrade notes

- **`BACKUP_ENCRYPTION_RECIPIENT` and `BACKUP_ENCRYPTION_KEY` together now allow at most 16 keys (each counted once, the key's own included); a node set with more doesn't boot.**
  Remove some before upgrading; `scripts/backup.sh` refuses the same count. No migration; rolling back lifts the cap.
  ([#3930](https://github.com/The-Verscienta/kiln_cms/pull/3930), part of [#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824) · [long form](docs/changelog/v1.18.0.md#backup-encryption-recipient-cap-upgrade))

- **Turn backup encryption on only after every node runs this release: an older node ignores the setting for the backups it starts or resumes itself. It refuses the later steps of a backup this release started encrypted, which then end canceled, never plaintext.**
  Rolled back to 1.17.x with encryption set, new backups are silently plaintext again; don't resume an encrypted backup from an older node. No migration.
  ([#3930](https://github.com/The-Verscienta/kiln_cms/pull/3930), part of [#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824) · [long form](docs/changelog/v1.18.0.md#backup-encryption-mixed-versions-upgrade))

- **One migration adds a nullable `api_keys.last_used_at` column. Existing keys start with no recorded use, so right after the upgrade the security posture's API keys check shows every key created more than 90 days ago as unused (Review) until that key's next request.**
  No new setting, nothing breaking.
  ([#2523](https://github.com/The-Verscienta/kiln_cms/issues/2523) · [long form](docs/changelog/v1.18.0.md#api-key-last-used-upgrade))

- **A saved admin allowlist that narrows the list now waits to be confirmed from an address on the new list within 10 minutes; a script that calls `CMS.save_site_admin_allowlist` gets a held save and must follow it with `CMS.confirm_site_admin_allowlist` (or use the release task).**
  One expand-only migration adds three nullable `pending_*` columns. Rolling back ignores a pending list and keeps enforcing the active one.
  ([#2494](https://github.com/The-Verscienta/kiln_cms/issues/2494) · [long form](docs/changelog/v1.18.0.md#admin-allowlist-confirm-upgrade))

- **An API key bound to networks is checked against the resolved client address: behind a proxy set `TRUSTED_PROXIES` or `CLIENT_IP_HEADER` before binding one, or every bound key is refused; on Fly.io and App Platform the bridge socket also needs `CLIENT_IP_HEADER`.**
  Rolling back fails open: a bound key works from anywhere again, so revoke such keys first if the binding matters. One expand-only migration adds `api_keys.allowed_cidrs`.
  ([#2494](https://github.com/The-Verscienta/kiln_cms/issues/2494) · [long form](docs/changelog/v1.18.0.md#api-key-networks-upgrade))

- **A field sync file that sets a `widget` on a group or flexible item sub-field can't be imported by 1.17.x or older; set those sub-fields' `"widget"` to `null` before moving the file to an older build.**
  No migration.
  ([#2673](https://github.com/The-Verscienta/kiln_cms/issues/2673) · [long form](docs/changelog/v1.18.0.md#sub-field-editor-inputs-upgrade))

- **Both security log CSV downloads gain an eighth, trailing `metadata` column; a script that reads the CSV by position keeps working, one that expects exactly seven columns must allow the eighth.**
  No migration.
  ([#2843](https://github.com/The-Verscienta/kiln_cms/issues/2843) · [long form](docs/changelog/v1.18.0.md#security-log-metadata-upgrade))

- **Two migrations add nullable columns, `site_registration.expire_unconfirmed_after_days` and `org_memberships.expired_at`, and a new daily job is scheduled by default (`KILN_REGISTRATION_EXPIRY_CRON`, `20 4 * * *`; `false` turns it off). It does nothing on a site until a standing admin sets the days.**
  A node on the previous release neither shows the setting nor runs the job; rolling back stops the expiry and the re-queue, and rows already rejected stay rejected.
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.18.0.md#registration-expiry-upgrade))

- **Fired `json` artifacts move to `format_version` 5 and each published document is re-fired when first read; on a large site run `mix kiln.refire_all` off-peak after the deploy, and always before a static export. Clients that validate against a saved schema must regenerate it.**
  The backlog can delay new publishes, `/api/sync` sends re-fired documents again, and the `json` `ETag` changes. No migration; rolling back is safe.
  ([#3970](https://github.com/The-Verscienta/kiln_cms/pull/3970), part of [#3951](https://github.com/The-Verscienta/kiln_cms/issues/3951) · [long form](docs/changelog/v1.18.0.md#artifact-updated-at-upgrade))

- **A deployment that sets its own Oban `queues:` list must add `readback: 3`, or no read-back check or sweep runs and a sweep job piles up every ten minutes, even with no page address approved. With `config/config.exs`'s list there is nothing to do.**
  One migration, which only adds two tables. New setting `KILN_READBACK_SWEEP_CRON` (`*/10 * * * *`; `false` turns the sweep off). Rolling back is safe.
  ([#3973](https://github.com/The-Verscienta/kiln_cms/pull/3973), part of [#3951](https://github.com/The-Verscienta/kiln_cms/issues/3951) · [long form](docs/changelog/v1.18.0.md#readback-checks-upgrade))

- **During a rolling deploy, don't rename, delete or import custom fields until every node runs this release: older nodes don't take the new lock, so a first value saved meanwhile can still be lost. Code that writes content or fields can now get a "changed, try again" error.**
  No migration; rolling back is safe.
  ([#3981](https://github.com/The-Verscienta/kiln_cms/pull/3981), closes [#3875](https://github.com/The-Verscienta/kiln_cms/issues/3875), [#3876](https://github.com/The-Verscienta/kiln_cms/issues/3876) · [long form](docs/changelog/v1.18.0.md#first-value-field-change-upgrade))

- **Below editor (anonymous, viewers, `draft_write` keys), `custom_fields` holds only the public fields the type defines, and a filter or sort on the whole map is a `400`: use `custom_filter` / `custom_sort`.**
  `?as_of=` reads leave out deleted and private fields, and `claim.ai_disclosure` in a provenance manifest can be absent: read that as "not stated". No migration.
  ([#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#custom-fields-read-below-editor-upgrade))

- **Clients that write as a field-limited editor or with a `draft_write` key must leave out fields hidden from them, and send every item of a flexible field with its `_id`.**
  Changing an entry's type needs `type_definition_id` in both types' `field_grants`, set from code, and drops some values. Grants on archived types now apply.
  ([#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#custom-fields-write-limits-upgrade))

- **If a script, API client or agent ever moved an entry to another content type, run the read-only query in the long form: a value that was private in the old type may sit in a public field of the new one.**
  Check each entry it lists and clear what shouldn't be public. Upgrading does not clean up entries moved earlier.
  ([#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#moved-entries-check-upgrade))

- **The `unpublished` webhook, and automation rules on it, now describe the page as it was live, not the draft: receivers should withdraw the `slug` it names, and not store it as the draft.**
  Only a published document is announced socially, so a `social_post` rule on `unpublished` stops posting: delete it or change its event.
  ([#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#unpublished-event-live-page-upgrade))

- **An update of a document that was published, unpublished or archived after it was read is refused: read it again and resend. The APIs answer `not_found`; overlay code gets `Ash.Error.Changes.StaleRecord`.**
  Overlay code: use the record a workflow call returns. Six internal actions no longer take content fields. No migration.
  ([#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#stale-state-update-upgrade))

### Known issues

- **Retyping a custom field leaves its stored values in the old type.**
  ([#3881](https://github.com/The-Verscienta/kiln_cms/issues/3881) · [long form](docs/changelog/v1.16.1.md#retyping-a-custom-field-leaves-its-stored-values-in-the-old-type))

- **Renaming an inactive form that shows a closed message breaks its links, and
  the save says only "Saved.".**
  ([#3894](https://github.com/The-Verscienta/kiln_cms/issues/3894) · [long form](docs/changelog/v1.16.1.md#renaming-an-inactive-form-that-shows-a-closed-message-breaks-its-links-and-the))

- **Presentation and the preview API open only the default-locale variant of a
  slug.**
  ([#3886](https://github.com/The-Verscienta/kiln_cms/issues/3886) · [long form](docs/changelog/v1.16.1.md#presentation-and-the-preview-api-open-only-the-default-locale-variant-of-a-slug))

- **A plugin field type whose `graphql_kind/1` raises makes API filters on its
  fields fail with a server error.**
  ([#3884](https://github.com/The-Verscienta/kiln_cms/issues/3884) · [long form](docs/changelog/v1.16.1.md#a-plugin-field-type-whose-graphqlkind1-raises-makes-api-filters-on-its-fields))

- **Audio and video processed during a storage outage of more than about a
  minute never get their poster, duration or probe, and no command redoes
  them.**
  ([#3295](https://github.com/The-Verscienta/kiln_cms/issues/3295) · [long form](docs/changelog/v1.16.1.md#audio-and-video-processed-during-a-storage-outage-of-more-than-about-a-minute))

- **Billing: memberships the provider keeps answering the same way (a 404, an
  unknown status) are retried every hour, and past 100 on one site the rest are
  never reconciled.**
  ([#3878](https://github.com/The-Verscienta/kiln_cms/issues/3878) · [long form](docs/changelog/v1.16.1.md#billing-memberships-the-provider-keeps-answering-the-same-way-a-404-an-unknown))

- **IndexNow's Dropped count says the URLs "waited more than a week", but it
  also counts URLs dropped because their host is no longer the site's.**
  ([#3895](https://github.com/The-Verscienta/kiln_cms/issues/3895) · [long form](docs/changelog/v1.16.1.md#indexnows-dropped-count-says-the-urls-waited-more-than-a-week-but-it-also))

- **Some custom field error messages stay in English for French and Spanish
  editors, and count messages read "at most 1 items".**
  ([#3882](https://github.com/The-Verscienta/kiln_cms/issues/3882) · [long form](docs/changelog/v1.16.1.md#some-custom-field-error-messages-stay-in-english-for-french-and-spanish-editors))

- **In the content editor, a connection drop of a second or so can leave the
  field you were typing in read-only.**
  ([#3978](https://github.com/The-Verscienta/kiln_cms/issues/3978) · [long form](docs/changelog/v1.18.0.md#in-the-content-editor-a-connection-drop-of-a-second-or-so-can-leave-the-field))

- **In the content editor, a message can cover the conflict banner's Reload
  latest button.**
  ([#3979](https://github.com/The-Verscienta/kiln_cms/issues/3979) · [long form](docs/changelog/v1.18.0.md#in-the-content-editor-a-message-can-cover-the-conflict-banners-reload-latest))

- **Restoring an earlier version in the content editor drops unsaved Settings
  and unsaved text without a warning.**
  ([#3969](https://github.com/The-Verscienta/kiln_cms/issues/3969) · [long form](docs/changelog/v1.18.0.md#restoring-an-earlier-version-in-the-content-editor-drops-unsaved-settings-and))

### Added

- **The fired `json` artifact carries `updated_at`, when its document was last written, so a site can check that the body it fetched includes the edit a webhook announced.**
  Compare with "at or after", never equality; it is optional, and absent from `?as_of=` reads.
  ([#3970](https://github.com/The-Verscienta/kiln_cms/pull/3970), part of [#3951](https://github.com/The-Verscienta/kiln_cms/issues/3951) · [long form](docs/changelog/v1.18.0.md#artifact-updated-at))

- **Page checks: approve a page address under a webhook endpoint (Webhooks → Page checks) and, after each publish, live edit or withdrawal, Kiln requests the page and records whether it shows the change, on the item's governance page, in its JSON export and in `mix kiln.propagation`.**
  Off until an admin approves an address. The page must carry a `kiln-revision` meta tag; one without it is never counted as verified (ADR 0119).
  ([#3973](https://github.com/The-Verscienta/kiln_cms/pull/3973), [#3975](https://github.com/The-Verscienta/kiln_cms/pull/3975), [#3951](https://github.com/The-Verscienta/kiln_cms/issues/3951) · [long form](docs/changelog/v1.18.0.md#readback-checks))

- **Backups are encrypted when written: with `BACKUP_ENCRYPTION_KEY(_FILE)` or `BACKUP_ENCRYPTION_RECIPIENT(_FILE)` set, the in-app dump and media parts, the pre-migrate dump and `scripts/backup.sh db`, `media` and `all` write `<name>.age` files to every key, never plaintext instead.**
  Checksums are of the ciphertext; `backup.sh` then needs `age` 1.3 or later on the host. Unset, nothing changes.
  ([#3930](https://github.com/The-Verscienta/kiln_cms/pull/3930), part of [#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824) · [long form](docs/changelog/v1.18.0.md#backups-encrypted-at-creation))

- **API keys record when they were last used, shown in a new Last used column on Operations → API keys; the security posture's API keys check now flags a key not used for 90 days, instead of any key created more than 180 days ago.**
  A use is recorded at most once an hour per key, and recording it never fails a request.
  ([#2523](https://github.com/The-Verscienta/kiln_cms/issues/2523) · [long form](docs/changelog/v1.18.0.md#api-key-last-used))

- **The Security notices for Kiln posture check (`core.security_notices`) and System's Updates card now match notices that name the plugin SDK (`kiln_plugin`) against the SDK version Kiln bundles; a covering notice is Fix now at any severity (ADR 0117).**
  ([#2626](https://github.com/The-Verscienta/kiln_cms/issues/2626) · [long form](docs/changelog/v1.18.0.md#sdk-security-notices))

- **A person (`:user`) custom field can hold several people, in order, each person once, with `min_items`/`max_items`; someone who leaves the site stays listed as Unavailable until an editor removes them.**
  No migration; the list is stored in the existing custom fields.
  ([#2681](https://github.com/The-Verscienta/kiln_cms/issues/2681) · [long form](docs/changelog/v1.18.0.md#people-list-field))

- **List fields (lists of values, multiple selects, lists of people) can be content list columns, with Has, Doesn't have and Number of items filters; CSV export joins the items with "; " and guards each one, and JSON export gives an array.**
  ([#2679](https://github.com/The-Verscienta/kiln_cms/issues/2679) · [long form](docs/changelog/v1.18.0.md#list-field-columns))

- **Formulas, title templates and slug patterns read list fields: `sum`, `avg` (new), `min`, `max` and `count` (new) use every item, and text joins the items with ", ".**
  ([#2682](https://github.com/The-Verscienta/kiln_cms/issues/2682) · [long form](docs/changelog/v1.18.0.md#formulas-read-lists))

- **Admin allowlist: a save that would narrow the list waits for a confirmation sent from an address on the new list, and lapses after 10 minutes if nobody confirms it, so a list that would lock the saver out no longer applies at once.**
  Widening the list or turning it off still applies immediately.
  ([#2494](https://github.com/The-Verscienta/kiln_cms/issues/2494) · [long form](docs/changelog/v1.18.0.md#admin-allowlist-confirm))

- **API keys can be bound to their own networks: from any other address the key is refused exactly as an invalid key is, and the security log records `api_key_network_refused`.**
  Up to 100 addresses or ranges, set when the key is created; a key with none works from anywhere, as before.
  ([#2494](https://github.com/The-Verscienta/kiln_cms/issues/2494) · [long form](docs/changelog/v1.18.0.md#api-key-networks))

- **Redirects can be exported and imported as CSV from `/editor/redirects`, with a dry-run preview and per-row errors; import adds or repoints and never deletes.**
  ([#2260](https://github.com/The-Verscienta/kiln_cms/issues/2260) · [long form](docs/changelog/v1.18.0.md#redirects-csv))

- **Group and flexible item sub-fields can choose their editor input: a select as radio buttons or a row of buttons, plain text on one line.**
  ([#2673](https://github.com/The-Verscienta/kiln_cms/issues/2673) · [long form](docs/changelog/v1.18.0.md#sub-field-editor-inputs))

- **Registrations → Settings can turn away unconfirmed registrations after 1 to 365 days: once a day, waiting rows whose applicant never confirmed their address are rejected, the account always kept and nobody emailed. Only a standing admin may set it.**
  Each row records `registration_rejected` with no person and the new metadata key `expired` `true`.
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.18.0.md#registration-expiry))

- **A registration the expiry turned away goes back in the queue when the applicant confirms through the confirmation link, or when they click Ask to be considered again on /account after confirming another way; the site's admins are told either way.**
  The Rejected tab badges such rows "Turned away automatically", and any invitation the applicant accepts lets them in over the expiry.
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.18.0.md#registration-requeue))

### Changed

- **A formula, title template or slug pattern that reads a list field used to skip it as empty; it now reads the items. Stored values are not backfilled: each record picks up the new value on its next save.**
  ([#2682](https://github.com/The-Verscienta/kiln_cms/issues/2682) · [long form](docs/changelog/v1.18.0.md#formulas-read-lists-change))

- **The site and instance security logs now show each event's details (such as `via: console`, `change: weakened`) under its row, and both security log CSV downloads gain a trailing `metadata` column (JSON).**
  ([#2843](https://github.com/The-Verscienta/kiln_cms/issues/2843) · [long form](docs/changelog/v1.18.0.md#security-log-metadata))

- **The second-factor code prompts no longer read the account's passkeys on each code; no visible change.**
  ([#2829](https://github.com/The-Verscienta/kiln_cms/issues/2829) · [long form](docs/changelog/v1.18.0.md#code-resolve-reads-no-passkeys))

- **On a site that erases unconfirmed applicants it rejects, the reject dialogs now say whether each account is erased or kept (Reject selected: how many of each); a row the dialog said is kept is never erased.**
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.18.0.md#reject-dialog-predicts-erasure))

- **A registration notice or security log retention notice opens in place in the bell and the inbox when read on the console it links to, instead of a full page load.**
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.18.0.md#notification-links-same-console))

- **Team lists viewers with no custom role apart, under Readers: the newest 50 with the total, Load more, and a search by email. Members keeps everyone with a tier or custom role to manage.**
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.18.0.md#team-readers))

- **A site's own single sign-on no longer refuses someone whose only membership on another site is a plain viewer one, with no temporary tier, audiences, custom role or scopes; any other membership elsewhere still refuses.**
  It applies on upgrade to viewers other sites already have.
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.18.0.md#site-sso-plain-viewer))

- **Publishing, unpublishing or archiving a document now stamps its `updated_at` once; recording which version is live used to stamp it again moments later.**
  Stored values are not rewritten, and there is nothing to do.
  ([#3973](https://github.com/The-Verscienta/kiln_cms/pull/3973), part of [#3951](https://github.com/The-Verscienta/kiln_cms/issues/3951) · [long form](docs/changelog/v1.18.0.md#publish-stamps-updated-at-once))

- **An open console page closes or reloads by itself when the temporary role it was opened with ends; editors that hold unsaved work stay open if the remaining role may save it.**
  An overlay page that needs a platform admin adds one hook.
  ([#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#open-page-temporary-role))

### Fixed

- **The "Security alerts reach someone" posture check counts Registration waiting as reaching someone only through a subscribed webhook or a registration notice recipient (a standing admin), no longer through the bell and email it never uses.**
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.18.0.md#posture-registration-pending))

- **The content editor's Document notes always list comment threads oldest first; before, a thread from 1 February could show above one from 31 January, and threads started within the same hour could swap.**
  ([#3967](https://github.com/The-Verscienta/kiln_cms/pull/3967) · [long form](docs/changelog/v1.18.0.md#document-notes-thread-order))

- **The content editor keeps unsaved related-record edits through a reload, a version restore or a field takeover, and unsaved Settings through a takeover; if a record with unsaved edits would leave its field, the page is held and a strip offers to discard them.**
  A Save stopped by a related record in a hidden field now names that field.
  ([#3971](https://github.com/The-Verscienta/kiln_cms/pull/3971) · [long form](docs/changelog/v1.18.0.md#editor-keeps-unsaved-card-edits))

- **In the content editor, the field you are in and the dates no longer keep an old value after a colleague saves or the connection drops, which the next keystroke then saved over the colleague's work. Typing not yet sent stays, with the conflict banner if they changed that field.**
  ([#3977](https://github.com/The-Verscienta/kiln_cms/pull/3977), closes [#3877](https://github.com/The-Verscienta/kiln_cms/issues/3877) · [long form](docs/changelog/v1.18.0.md#editor-stale-focused-field))

- **Text typed in the content editor while the connection is down, in any field or rich-text block, comes back after the reconnect and is saved as usual. If someone else saved meanwhile, it stays on screen under the conflict banner and their version is not touched.**
  What can't be put back, such as an added block or a half-written comment, is announced.
  ([#3982](https://github.com/The-Verscienta/kiln_cms/pull/3982), closes [#3972](https://github.com/The-Verscienta/kiln_cms/issues/3972) · [long form](docs/changelog/v1.18.0.md#editor-offline-text))

- **Publishing, unpublishing or archiving while a custom field is being renamed or reshaped no longer puts old values back over the renamed one or drops a pending draft's fields; copying shared fields to translations no longer loses it either.**
  ([#3981](https://github.com/The-Verscienta/kiln_cms/pull/3981), closes [#3876](https://github.com/The-Verscienta/kiln_cms/issues/3876) · [long form](docs/changelog/v1.18.0.md#publish-during-field-change))

- **A custom field's first value, saved while the field is being renamed, reshaped or deleted, is now refused as changed elsewhere instead of silently lost. The editor keeps your text; enter it again in the renamed field.**
  API updates get the usual stale-record error; a create is asked to save again. A field import or `mix kiln.join.retire` kept waiting for ten seconds in all says to try again.
  ([#3981](https://github.com/The-Verscienta/kiln_cms/pull/3981), closes [#3875](https://github.com/The-Verscienta/kiln_cms/issues/3875) · [long form](docs/changelog/v1.18.0.md#first-value-field-change))

### Security

- **Values of private custom fields could be read without signing in: through a filter or sort on the whole `custom_fields` map, `?as_of=` reads, GraphQL subscriptions, the provenance manifest, and entries moved to another type.**
  Affects 1.5.0 up to 1.17.x.
  ([GHSA-4mf2-25jx-gfxj](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-4mf2-25jx-gfxj) · [#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#private-custom-fields-readable))

- **An editor limited to certain fields could get around the limit, by changing an entry's type, restoring a version, or on an archived type, and could learn a hidden field's value from the answer to a write.**
  Affects 0.5.0 up to 1.17.x, on sites that use field grants.
  ([#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#field-limited-editors))

- **Taking down a page with saved, unpublished changes sent those changes to `unpublished` webhooks, automation rules and social posts.**
  Affects 0.8.0 up to 1.17.x.
  ([GHSA-qmh7-8wg7-4wc4](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-qmh7-8wg7-4wc4) · [#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#unpublished-event-carried-draft))

- **An editor without publish permission could set an unpublish date on a live page, by sending an update based on a copy read while it was a draft.**
  Affects 1.9.0 up to 1.17.x.
  ([GHSA-54q6-q8jh-pmhh](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-54q6-q8jh-pmhh) · [#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#unpublish-date-on-live-page))

- **A console page opened with a temporary role kept working after the role ended, until it was reloaded.**
  Affects 0.9.0 up to 1.17.x.
  ([GHSA-45wh-9v3m-487p](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-45wh-9v3m-487p) · [#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#console-pages-outlived-a-temporary-role))

- **A registration made on one site with someone's address could block that person from another site's own single sign-on.**
  Affects 1.9.0 up to 1.17.x, on installations with more than one site.
  ([GHSA-cfm8-x8qg-69cx](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-cfm8-x8qg-69cx) · [#3989](https://github.com/The-Verscienta/kiln_cms/pull/3989) · [long form](docs/changelog/v1.18.0.md#registration-blocked-site-sso))

## [1.17.0] - 2026-12-17

Long form: [docs/changelog/v1.17.0.md](docs/changelog/v1.17.0.md) —
the 1.17.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.17.md](docs/whats-new/v1.17.md).

### Upgrade notes

- **With a human-verification provider, browser password sign-ins are now asked for the check while failed sign-ins across many accounts are past the alert's thresholds (50 unresolved addresses or 500 failures in 15 minutes); browsers that signed in to that account before are not. On by default: set `KILN_SIGN_IN_INSTANCE_CHALLENGE=false` to keep only the alert.**
  Also set `CHALLENGE_API_SIGN_IN` to `true` or `false`: its default is deprecated, and an unset value now logs a boot warning and a posture Review. No migration; rolling back is safe.
  ([long form](docs/changelog/v1.17.0.md#installation-wide-sign-in-check-upgrade))

- **Fly.io and DigitalOcean App Platform with an admin allowlist: a page's live connection is now judged on your own address as well as the page load's; on a dual-stack network, list both your IPv4 and your IPv6 ranges.**
  `x-kiln-client-ip` is now reserved and stripped from every request. No migration, no new setting.
  ([#2494](https://github.com/The-Verscienta/kiln_cms/issues/2494) · [long form](docs/changelog/v1.17.0.md#platform-client-ip-sockets-upgrade))

- **Two new security alert kinds are on by default, `form_held_wrong_host` and `registration_pending`; existing webhook endpoints receive neither until an admin ticks it, and a site whose alerts go only by webhook reads Review on the security posture page until it ticks them or turns them off.**
  No migration, no setting.
  ([#2503](https://github.com/The-Verscienta/kiln_cms/issues/2503), [#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.17.0.md#new-alert-kinds-webhook-only-upgrade))

- **Code calling `Accounts.approve_registration_by_invitation/3` must pass `invitation_id` instead of `invited_at`/`via`; a mismatched invitation is refused with `RegistrationRefused` reason `:invitation_mismatch`.**
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.17.0.md#approve-registration-by-invitation-upgrade))

- **Two indexes (on `published_artifacts` and `webhook_deliveries`) are built CONCURRENTLY on boot, so a large site's first boot migrates for longer without blocking writes; `/api/sync` clients receive every document again after the next re-fire sweep.**
  ([#2584](https://github.com/The-Verscienta/kiln_cms/issues/2584) · [long form](docs/changelog/v1.17.0.md#refire-follow-ups-upgrade))

### Known issues

- **Retyping a custom field leaves its stored values in the old type.**
  ([#3881](https://github.com/The-Verscienta/kiln_cms/issues/3881) · [long form](docs/changelog/v1.16.1.md#retyping-a-custom-field-leaves-its-stored-values-in-the-old-type))

- **Renaming a custom field while content is being saved can leave a value under
  the old name, and the next save drops it.**
  ([#3875](https://github.com/The-Verscienta/kiln_cms/issues/3875), [#3876](https://github.com/The-Verscienta/kiln_cms/issues/3876) · [long form](docs/changelog/v1.16.1.md#renaming-a-custom-field-while-content-is-being-saved-can-leave-a-value-under))

- **In the content editor, a field left with the caret in it can send its old
  value after a co-editor changed it.**
  ([#3877](https://github.com/The-Verscienta/kiln_cms/issues/3877) · [long form](docs/changelog/v1.16.1.md#in-the-content-editor-a-field-left-with-the-caret-in-it-can-send-its-old-value))

- **Renaming an inactive form that shows a closed message breaks its links, and
  the save says only "Saved.".**
  ([#3894](https://github.com/The-Verscienta/kiln_cms/issues/3894) · [long form](docs/changelog/v1.16.1.md#renaming-an-inactive-form-that-shows-a-closed-message-breaks-its-links-and-the))

- **Presentation and the preview API open only the default-locale variant of a
  slug.**
  ([#3886](https://github.com/The-Verscienta/kiln_cms/issues/3886) · [long form](docs/changelog/v1.16.1.md#presentation-and-the-preview-api-open-only-the-default-locale-variant-of-a-slug))

- **A plugin field type whose `graphql_kind/1` raises makes API filters on its
  fields fail with a server error.**
  ([#3884](https://github.com/The-Verscienta/kiln_cms/issues/3884) · [long form](docs/changelog/v1.16.1.md#a-plugin-field-type-whose-graphqlkind1-raises-makes-api-filters-on-its-fields))

- **Audio and video processed during a storage outage of more than about a
  minute never get their poster, duration or probe, and no command redoes
  them.**
  ([#3295](https://github.com/The-Verscienta/kiln_cms/issues/3295) · [long form](docs/changelog/v1.16.1.md#audio-and-video-processed-during-a-storage-outage-of-more-than-about-a-minute))

- **Billing: memberships the provider keeps answering the same way (a 404, an
  unknown status) are retried every hour, and past 100 on one site the rest are
  never reconciled.**
  ([#3878](https://github.com/The-Verscienta/kiln_cms/issues/3878) · [long form](docs/changelog/v1.16.1.md#billing-memberships-the-provider-keeps-answering-the-same-way-a-404-an-unknown))

- **IndexNow's Dropped count says the URLs "waited more than a week", but it
  also counts URLs dropped because their host is no longer the site's.**
  ([#3895](https://github.com/The-Verscienta/kiln_cms/issues/3895) · [long form](docs/changelog/v1.16.1.md#indexnows-dropped-count-says-the-urls-waited-more-than-a-week-but-it-also))

- **Some custom field error messages stay in English for French and Spanish
  editors, and count messages read "at most 1 items".**
  ([#3882](https://github.com/The-Verscienta/kiln_cms/issues/3882) · [long form](docs/changelog/v1.16.1.md#some-custom-field-error-messages-stay-in-english-for-french-and-spanish-editors))

### Added

- **Browsers that completed a sign-in get an encrypted, host-only known-device cookie (`__Host-kiln_known_device`, 90 days) that spares them the network and installation-wide human-verification checks for that same account on that same site.**
  Every per-account and per-address check still applies; a password change, an authenticator-app reset or an email change voids it. Nothing is stored on the server; the sign-in pages are now `no-store`.
  ([long form](docs/changelog/v1.17.0.md#known-device-cookie))

- **Installation-wide human-verification check on `/sign-in` while failed sign-ins across many accounts are past the `sign_in_velocity` thresholds, in this window or the one before; `KILN_SIGN_IN_INSTANCE_CHALLENGE` turns it off.**
  Browser only, provider only. The event gains `installation_challenge`, the alert email says so, and `[:kiln_cms, :sign_in, :velocity]` gains `:instance_pressure`, `:instance_pressure_state` and `:known_device`.
  ([long form](docs/changelog/v1.17.0.md#installation-wide-sign-in-check))

- **`scripts/restore.sh` restores encrypted (`.age`) backups with the key in `RESTORE_IDENTITY_FILE` (or the server's own), and `scripts/backup.sh verify` decrypts and lists them in key mode; no decrypted copy touches the disk. Needs `age` 1.3 or later on the host.**
  Nothing writes encrypted backups yet.
  ([#3923](https://github.com/The-Verscienta/kiln_cms/pull/3923), part of [#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824) · [long form](docs/changelog/v1.17.0.md#restore-sh-decrypts-age-backups))

- **`bin/backup verify` and `bin/backup preflight` decrypt encrypted (`.age`) backups in memory with `--identity-file ABS_PATH`, or the node's key in key mode, adding a `decrypt` check; no plaintext touches the disk, and `age` isn't needed. A key that can't decrypt fails verify and blocks the preflight.**
  Nothing writes encrypted backups yet. `bin/backup verify` now also refuses to run when it can't turn off core files, as `preflight` did.
  ([#3924](https://github.com/The-Verscienta/kiln_cms/pull/3924), part of [#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824) · [long form](docs/changelog/v1.17.0.md#bin-backup-decrypts-age-backups))

- **A form's first entry held because its human-verification check was completed on another host now raises a security alert, `form_held_wrong_host`, on by default.** See [Review held submissions](docs/human-verification.md#review-held-submissions).
  ([#2503](https://github.com/The-Verscienta/kiln_cms/issues/2503) · [long form](docs/changelog/v1.17.0.md#form-held-wrong-host-alert))

- **Registrations: bulk reject (selected rows, or every unconfirmed row older than N days), a "rejected here" warning when inviting, and a webhook-only `registration_pending` security alert.**
  ([#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.17.0.md#registration-bulk-reject))

- **`mix kiln.refire_all` takes `--org`/`--site` and purges each site once at the end of a `--notify` sweep, change-feed `updated` events carry `reason: "refire"`, and admins can redeliver an endpoint's failed webhooks in one go (ADR 0114).**
  ([#2584](https://github.com/The-Verscienta/kiln_cms/issues/2584) · [long form](docs/changelog/v1.17.0.md#refire-follow-ups))

### Changed

- **`POST /api/auth/sign_in` with `CHALLENGE_API_SIGN_IN` on counts its 3 free attempts per address and client (IPv4 address or IPv6 `/64`), with a ceiling of 10 per address across all clients and doors, and reads the network count for IPv6 clients only.**
  Failures from one client no longer make another client's sign-ins to the same address draw a widget. Installation-wide pressure is never read on the API.
  ([long form](docs/changelog/v1.17.0.md#api-sign-in-per-client-count))

- **The Human verification posture check says why `POST /api/auth/sign_in` is unchallenged: `CHALLENGE_API_SIGN_IN` unset, unreadable or `false`, each with its own text, and gains the fact `api_sign_in_setting`.**
  ([long form](docs/changelog/v1.17.0.md#human-verification-posture-api-sign-in))

- **Account administration, policy matrix and threat model: how invitation mail
  is budgeted per site under a per-address ceiling across sites (shipped in
  1.16.1), and the `invitation_site_mail_budget` and `invitation_tenant_ceiling`
  settings. Docs only.**
  ([long form](docs/changelog/v1.17.0.md#account-administration-policy-matrix-and-threat-model-how-invitation-mail-is))

- **`/api/sync` deltas include documents whose artifact was re-fired without an edit (upgrade sweep, fragment, custom-field or SEO changes), with an unchanged `updated_at`; after an upgrade sweep, expect the next deltas to carry most of the site.**
  ([#2584](https://github.com/The-Verscienta/kiln_cms/issues/2584) · [long form](docs/changelog/v1.17.0.md#api-sync-reports-refires))

### Fixed

- **The security log no longer records a false `role_granted` when the billing recompute or the legacy carry meets a membership that already exists; the event named that row's role, which could be `admin`. Nothing was granted.**
  ([#3921](https://github.com/The-Verscienta/kiln_cms/pull/3921) · [long form](docs/changelog/v1.17.0.md#upsert-role-granted))

- **On Fly.io and DigitalOcean App Platform, live connections, collaborative editing and the visual-editing socket now see the visitor's address, so the admin allowlist, IP block list and sign-in limits judge the visitor rather than the platform proxy (ADR 0115).**
  The admin allowlist and IP block screens link their lock-out recovery guides.
  ([#2494](https://github.com/The-Verscienta/kiln_cms/issues/2494) · [long form](docs/changelog/v1.17.0.md#platform-client-ip-sockets))

### Security

- **A GraphQL request could make `absinthe` process its variable values over and
  over, tying up the server; upgraded `absinthe` 1.14.1 → 1.14.2 to clear it
  (GHSA-qxc5-q82w-4wjr / EEF-CVE-2026-149194, high).**
  ([#3928](https://github.com/The-Verscienta/kiln_cms/issues/3928) · [long form](docs/changelog/v1.17.0.md#a-graphql-request-could-make-absinthe-process-its-variable-values-over-and-over))

### Deprecated

- **The default of `CHALLENGE_API_SIGN_IN` (off): 2.0.0, no earlier than 2027-06-17, challenges `POST /api/auth/sign_in` by default wherever a human-verification provider is configured.**
  Set it to `true` or `false` now; `false` keeps today's behaviour after the change.
  ([long form](docs/changelog/v1.17.0.md#challenge-api-sign-in-default-deprecated))

## [1.16.1] - 2026-12-16

Long form: [docs/changelog/v1.16.1.md](docs/changelog/v1.16.1.md) —
the 1.16.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

A fixes and hardening release: it closes three of the 1.16.0 known issues and part of a fourth, and fixes seven security advisories. It carries one additive migration (an `api_keys.live_writes` column, default false), which a 1.16.0 node ignores. What's new in 1.16 and which known issues are now fixed: [docs/whats-new/v1.16.md](docs/whats-new/v1.16.md).

### Upgrade notes

- **Sites with `KILN_SCANNER_BLOCKING` on: requests that carry browser Fetch Metadata (`Sec-Fetch-*`) now count toward the 404 guard, so a browser visitor can be blocked; `/wp-includes` is no longer a default bait path.**
  Overlays that set `bait_paths` keep their list; drop `/wp-includes` from it on a site migrated from WordPress. No migration; rolling back restores the old behaviour.
  ([long form](docs/changelog/v1.16.1.md#scanner-guard-browser-misses-upgrade))

- **Newsletter confirmations and form autoresponders past new hourly ceilings and a per-address daily budget are withheld without telling anyone; check the defaults against your traffic: `KILN_ANONYMOUS_MAIL_SITE_HOURLY` 300, `KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY` 10000, `KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY` 5.**
  Watch the warning log line or the `[:kiln_cms, :anonymous_mail, :withheld]` event. No migration; rolling back is safe.
  ([long form](docs/changelog/v1.16.1.md#anonymous-mail-ceilings-upgrade))

- **A site whose security log retention is below 90 days now keeps events for 90 days and can't save a lower value; set `KILN_SECURITY_LOG_MIN_RETENTION_DAYS` to lower the minimum.**
  The stored value is left as it is and the Security log page says it is below the minimum. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.16.1.md#security-log-minimum-retention-upgrade))

- **Editors whose `readable_types` scope leaves a content type out don't see, join or get mail about its comments and tasks, published content included; viewers are not mentionable and get no comment mail.**
  Tasks already assigned to such an editor leave their queue and digest; admins still see them. Widen the role's or member's read scope on `/editor/team` where that is wanted. No migration; rolling back is safe.
  ([long form](docs/changelog/v1.16.1.md#editorial-read-scope-upgrade))

- **MCP: `update_tag`, `update_category`, `create_content_link` and `update_content_link` now need a read + write key minted with Live writes; existing keys lose them at deploy.**
  To keep them, mint a new key with Live writes at `/editor/api-keys`. Ships a migration in a patch release (adds `api_keys.live_writes`, boolean, default false); rolling back is safe.
  ([long form](docs/changelog/v1.16.1.md#mcp-live-writes-upgrade))

- **`GET /api/ask` returns `answer` as plain text: a front end that rendered it as Markdown or HTML now gets text with links, images, emphasis and code fences removed and list nesting flattened.**
  Render it as text and build citation links from `sources[].url`. No server-side step.
  ([long form](docs/changelog/v1.16.1.md#ask-answer-plain-text-upgrade))

- **Human verification: with a provider and `CHALLENGE_API_SIGN_IN` off, the posture check now says Review; every address's sign-in check count starts again on upgrade.**
  During a rolling deploy old and new nodes count separately until it finishes. No migration; rolling back is safe.
  ([long form](docs/changelog/v1.16.1.md#failed-sign-in-count-upgrade))

### Known issues

- **Retyping a custom field leaves its stored values in the old type.**
  ([#3881](https://github.com/The-Verscienta/kiln_cms/issues/3881) · [long form](docs/changelog/v1.16.1.md#retyping-a-custom-field-leaves-its-stored-values-in-the-old-type))

- **Renaming a custom field while content is being saved can leave a value under
  the old name, and the next save drops it.**
  ([#3875](https://github.com/The-Verscienta/kiln_cms/issues/3875), [#3876](https://github.com/The-Verscienta/kiln_cms/issues/3876) · [long form](docs/changelog/v1.16.1.md#renaming-a-custom-field-while-content-is-being-saved-can-leave-a-value-under))

- **In the content editor, a field left with the caret in it can send its old
  value after a co-editor changed it.**
  ([#3877](https://github.com/The-Verscienta/kiln_cms/issues/3877) · [long form](docs/changelog/v1.16.1.md#in-the-content-editor-a-field-left-with-the-caret-in-it-can-send-its-old-value))

- **Renaming an inactive form that shows a closed message breaks its links, and
  the save says only "Saved.".**
  ([#3894](https://github.com/The-Verscienta/kiln_cms/issues/3894) · [long form](docs/changelog/v1.16.1.md#renaming-an-inactive-form-that-shows-a-closed-message-breaks-its-links-and-the))

- **Presentation and the preview API open only the default-locale variant of a
  slug.**
  ([#3886](https://github.com/The-Verscienta/kiln_cms/issues/3886) · [long form](docs/changelog/v1.16.1.md#presentation-and-the-preview-api-open-only-the-default-locale-variant-of-a-slug))

- **A plugin field type whose `graphql_kind/1` raises makes API filters on its
  fields fail with a server error.**
  ([#3884](https://github.com/The-Verscienta/kiln_cms/issues/3884) · [long form](docs/changelog/v1.16.1.md#a-plugin-field-type-whose-graphqlkind1-raises-makes-api-filters-on-its-fields))

- **Audio and video processed during a storage outage of more than about a
  minute never get their poster, duration or probe, and no command redoes
  them.**
  ([#3295](https://github.com/The-Verscienta/kiln_cms/issues/3295) · [long form](docs/changelog/v1.16.1.md#audio-and-video-processed-during-a-storage-outage-of-more-than-about-a-minute))

- **Billing: memberships the provider keeps answering the same way (a 404, an
  unknown status) are retried every hour, and past 100 on one site the rest are
  never reconciled.**
  ([#3878](https://github.com/The-Verscienta/kiln_cms/issues/3878) · [long form](docs/changelog/v1.16.1.md#billing-memberships-the-provider-keeps-answering-the-same-way-a-404-an-unknown))

- **IndexNow's Dropped count says the URLs "waited more than a week", but it
  also counts URLs dropped because their host is no longer the site's.**
  ([#3895](https://github.com/The-Verscienta/kiln_cms/issues/3895) · [long form](docs/changelog/v1.16.1.md#indexnows-dropped-count-says-the-urls-waited-more-than-a-week-but-it-also))

- **Some custom field error messages stay in English for French and Spanish
  editors, and count messages read "at most 1 items".**
  ([#3882](https://github.com/The-Verscienta/kiln_cms/issues/3882) · [long form](docs/changelog/v1.16.1.md#some-custom-field-error-messages-stay-in-english-for-french-and-spanish-editors))

### Added

- **Failed password sign-ins are counted across accounts, per network and for the installation: `/sign-in` asks a network with many unresolved addresses for the human-verification check, and the installation past its thresholds records `sign_in_velocity_exceeded` and raises the platform alert `sign_in_velocity`.**
  A signal, not a refusal. The API sign-in never reads the network count. A platform admin can turn the alert off.
  ([long form](docs/changelog/v1.16.1.md#failed-sign-ins-across-accounts))

- **`KILN_CRYPTO_PROFILE=pq_required` refuses classical key exchange on
  Postgres, the mail relays, backup destinations and webhooks (TLS 1.3 with
  `x25519mlkem768` only; SSH `mlkem768x25519-sha256`), and refuses to boot
  without the hybrid.**
  ([#3822](https://github.com/The-Verscienta/kiln_cms/issues/3822) · [long form](docs/changelog/v1.16.1.md#kilncryptoprofilepqrequired-refuses-classical-key-exchange-on-postgres-the-mail))

- **Audience changes are in the security log: granting or removing a member's audiences on a site records `audiences_changed`, with who did it, what was added and removed, and the set before and after.**
  Recorded from the audiences panel, membership edits, new memberships and the billing recompute; a save that changes nothing records nothing. No alert, no migration.
  ([#3395](https://github.com/The-Verscienta/kiln_cms/issues/3395) · [long form](docs/changelog/v1.16.1.md#audiences-changed-event))

### Changed

- **A site's security log keeps events for at least the operator's minimum (`KILN_SECURITY_LOG_MIN_RETENTION_DAYS`, 90 days), and shortening its retention notifies the site's admins.**
  Every change is recorded as `security_log_retention_changed`; a shorter window also sends an unmutable notice and, for a site with member admins, a platform notice.
  ([long form](docs/changelog/v1.16.1.md#security-log-minimum-retention))

- **Comments and tasks follow the editorial read scope (`readable_types`): an editor sees, adds to, assigns and works on the discussions and tasks of the content types their scope covers, and mentions, task pickers and comment and task mail follow the same rule.**
  ([long form](docs/changelog/v1.16.1.md#editorial-read-scope))

- **API keys gain a Live writes capability, chosen at mint; MCP writes never set a publish date or edit a scheduled record; API-key writes to taxonomy and links record `api_key_live_write`.**
  `/mcp` also sends server instructions and tool annotations. JSON:API and GraphQL rules are unchanged.
  ([long form](docs/changelog/v1.16.1.md#mcp-live-writes-capability))

- **`GET /api/ask` answers are plain text with `[n]` citation markers: markup is removed, Markdown links collapse to their label, and link-like text stays only when one of the returned sources contains it. JSON keys and types are unchanged.**
  ([long form](docs/changelog/v1.16.1.md#ask-answer-plain-text) · [docs](docs/rag.md#the-answer-is-plain-text))

- **The sign-in check counts per client range (an IPv4 address, an IPv6 `/64`), and a right password hands back only the free attempt its own attempt used, in the current window.**
  ([long form](docs/changelog/v1.16.1.md#challenge-counts-per-client-range))

- **The Human verification posture check says Review when browser sign-ins are checked and `POST /api/auth/sign_in` is not (`CHALLENGE_API_SIGN_IN` off).**
  ([long form](docs/changelog/v1.16.1.md#posture-api-sign-in-unchallenged))

- **New guide, [Post-quantum key exchange](docs/post-quantum.md): which edges
  negotiate `X25519MLKEM768` and how to check from outside, the Postgres 18
  `ssl_groups` setting it needs (its default leaves the hybrid out), and a
  checklist for sites that hold health data. Docs only.**
  ([#3823](https://github.com/The-Verscienta/kiln_cms/issues/3823))

- **Human verification guide: how a server relaying form submissions passes the visitor's IP (`TRUSTED_PROXIES` and `X-Forwarded-For`), and the one honeypot answer a bot can tell apart. Docs only.**
  (part of [#2503](https://github.com/The-Verscienta/kiln_cms/issues/2503) · [long form](docs/changelog/v1.16.1.md#relay-visitor-ip-and-honeypot-docs))

- **Newsletter confirmation mail and form autoresponders count against hourly ceilings per site and per deployment, and one address gets at most five confirmation mails a day from all sites together.**
  Past a limit only that mail is withheld; the page the visitor sees is unchanged. Per-address budgets now treat Gmail's dots and `googlemail.com` as one mailbox.
  ([long form](docs/changelog/v1.16.1.md#anonymous-mail-ceilings))

- **404 guard: browser Fetch Metadata headers give a client an allowance of `threshold` misses per window instead of exempting it; a browser-only client is blocked on miss `2 × threshold + 1` (121 by default), and bait paths count whatever headers a request carries.**
  The `ip_auto_blocked` event gains `fetch_metadata: true` when the tripping request carried them. See [ADR 0113](docs/decisions/0113-browser-fetch-metadata-sizes-a-404-allowance-and-never-exempts-a-request-from-the-scanner-guard.md).
  ([long form](docs/changelog/v1.16.1.md#scanner-guard-browser-misses))

### Fixed

- **Demo mode: `KilnCMS.Demo.capture_golden!()` refuses a snapshot whose media items reference files the store doesn't have, and each reset logs any golden media files that are missing and counts them in its summary.**
  Such a snapshot restored broken images on every reset with nothing reporting it. Re-upload or delete those items, or pass `allow_missing_media: true`. Files in an image backend or a site's own store aren't checked.
  ([#2155](https://github.com/The-Verscienta/kiln_cms/issues/2155) · [docs](docs/demo-mode.md#3-media))
- **After a rollback, a section layout written by a newer release no longer breaks its type: it shows as an accordion, and `KilnCMS.Release.prune_section_layouts(delete_unloadable: true)` deletes the ones no field is in.**
  The editor, fields admin, field Save and delete, schema export, field sync and boot sweep stop failing on it; the Sections panel shows "From a newer release".
  ([#3293](https://github.com/The-Verscienta/kiln_cms/issues/3293) · [long form](docs/changelog/v1.16.1.md#section-layouts-newer-release))

- **Editing a group or item-type sub-field keeps a default set through the API, and billing says "That tier no longer exists." when you edit, delete or save a tier another admin deleted.**
  ([#3409](https://github.com/The-Verscienta/kiln_cms/issues/3409) · [long form](docs/changelog/v1.16.1.md#sub-field-default-and-deleted-tier))

- **The developer admin (AshAdmin, `/admin`) no longer offers a permanent delete for media, which removed the row but left its files in storage; delete media permanently from the media library's trash.**
  (part of [#3295](https://github.com/The-Verscienta/kiln_cms/issues/3295) · [long form](docs/changelog/v1.16.1.md#ashadmin-media-purge-removed))

- **A page whose parent is in the trash can take child pages and is offered in the Parent picker, under "Parent in the trash"; trashed ancestors still count toward the five-level limit.**
  ([#3378](https://github.com/The-Verscienta/kiln_cms/issues/3378) · [long form](docs/changelog/v1.16.1.md#trashed-ancestor-takes-children))

- **A media item someone trashed can no longer be edited from a details panel or an API request that loaded it earlier: the save is refused instead of written into the trashed item and re-firing the pages that use it.**
  ([#2891](https://github.com/The-Verscienta/kiln_cms/issues/2891) · [long form](docs/changelog/v1.16.1.md#trashed-media-refuses-edits))

- **Editor: Mark reviewed and a new Parent now refresh other open editors; a refused Discard keeps autosaving the pending text; a co-editor's passphrase change counts as a Settings change.**
  ([#3285](https://github.com/The-Verscienta/kiln_cms/issues/3285) · [long form](docs/changelog/v1.16.1.md#editor-coeditor-gaps))

- **Collaboration (`:collab_prototype` only): a tab that fell back to single-user editing no longer counts in the persister election, so the room's text is still saved.**
  ([#3387](https://github.com/The-Verscienta/kiln_cms/issues/3387) · [long form](docs/changelog/v1.16.1.md#collab-solo-tab-election))

- **Publishing a working copy no longer reports a false conflict after a cleared reference or a shared-field sync rewrote it: when the copy had never changed the rewritten field, its recorded base now follows the copy, as it already did for a field rename.**
  ([#3373](https://github.com/The-Verscienta/kiln_cms/issues/3373) · [long form](docs/changelog/v1.16.1.md#working-copy-rebase-follows-the-copy))

- **Renaming a custom field now keeps its per-field grants and saved views: role and membership grants, default-site user grants, and saved-view conditions and field sorts, and chosen content-list columns move to the new name in the same transaction.**
  ([#3374](https://github.com/The-Verscienta/kiln_cms/issues/3374) · [long form](docs/changelog/v1.16.1.md#rename-moves-grants-and-saved-views))

- **A per-site settings read whose database connection goes away mid-checkout now falls back for that request instead of crashing the page, and no longer crashes every caller waiting on the same setting.**
  ([#3314](https://github.com/The-Verscienta/kiln_cms/issues/3314) · [long form](docs/changelog/v1.16.1.md#settings-read-checkout-exit))

- **A refused dropdown change on a reference field now snaps back in the browser: since 1.16.0 the editor refused it, but the dropdown kept showing the refused record. Nothing was saved wrongly.**
  ([#3792](https://github.com/The-Verscienta/kiln_cms/issues/3792) · [long form](docs/changelog/v1.16.1.md#refused-dropdown-snaps-back))

### Security

- **AshPhoenix `FilterForm` filters could reference fields the actor's field
  policies hide; upgraded `ash_phoenix` 2.3.26 → 2.3.27 to clear it
  (GHSA-9j89-x2fw-gqv7 / EEF-CVE-2026-149224, medium).**
  ([#3905](https://github.com/The-Verscienta/kiln_cms/issues/3905) · [long form](docs/changelog/v1.16.1.md#ashphoenix-filterform-filters-could-reference-fields-the-actors-field-policies))

- **Text in stored content could steer an MCP agent holding any read + write key
  into live tag, category and content link changes that left no audit trail
  (GHSA-9cgw-vx6f-jrvx, medium).**
  ([GHSA-9cgw-vx6f-jrvx](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-9cgw-vx6f-jrvx) · [long form](docs/changelog/v1.16.1.md#text-in-stored-content-could-steer-an-mcp-agent-holding-any-read-write-key-into))

- **With smart 404 blocking on, a scanner that sent browser Fetch Metadata
  headers was never counted or blocked, even on bait paths (GHSA-9r5c-47gh-7qww,
  low).**
  ([GHSA-9r5c-47gh-7qww](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-9r5c-47gh-7qww) · [long form](docs/changelog/v1.16.1.md#with-smart-404-blocking-on-a-scanner-that-sent-browser-fetch-metadata-headers))

- **A site admin could spend an address's invitation budget, so no other site's
  admin, platform admins included, could invite that address for the rest of the
  hour (GHSA-5h4g-q7xm-227f, low).**
  ([GHSA-5h4g-q7xm-227f](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-5h4g-q7xm-227f) · [long form](docs/changelog/v1.16.1.md#a-site-admin-could-spend-an-addresss-invitation-budget-so-no-other-sites-admin))

- **Editors whose `readable_types` scope leaves a content type out could read
  the open tasks (notes, due dates) on its drafts and get mention mail about
  them (GHSA-6jpf-g5rj-xgwq, low).**
  ([GHSA-6jpf-g5rj-xgwq](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-6jpf-g5rj-xgwq) · [long form](docs/changelog/v1.16.1.md#editors-whose-readabletypes-scope-leaves-a-content-type-out-could-read-the-open))

- **A site admin could shorten the site's security log retention to one day, and
  the change raised no alert (GHSA-h688-3q5j-664w, low).**
  ([GHSA-h688-3q5j-664w](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-h688-3q5j-664w) · [long form](docs/changelog/v1.16.1.md#a-site-admin-could-shorten-the-sites-security-log-retention-to-one-day-and-the))

- **Newsletter sign-up had no site-wide cap on confirmation mail, so it could be
  used to flood other people's inboxes (GHSA-xg77-9r6m-375x, low).**
  ([GHSA-xg77-9r6m-375x](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-xg77-9r6m-375x) · [long form](docs/changelog/v1.16.1.md#newsletter-sign-up-had-no-site-wide-cap-on-confirmation-mail-so-it-could-be))

- **`GET /api/ask` returned the model's answer with markup and links intact, so
  a crafted question or injected content could put links or HTML into a front
  end that rendered it (GHSA-348v-48wj-7cr3, low).**
  ([GHSA-348v-48wj-7cr3](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-348v-48wj-7cr3) · [long form](docs/changelog/v1.16.1.md#get-apiask-returned-the-models-answer-with-markup-and-links-intact-so-a-crafted))

## [1.16.0] - 2026-12-15

Long form: [docs/changelog/v1.16.0.md](docs/changelog/v1.16.0.md) —
the 1.16.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.16.md](docs/whats-new/v1.16.md).

### Upgrade notes

- **Events: rolling back past this release turns any yearly rule with a BYDAY ordinal beyond ±5 (`FREQ=YEARLY;BYDAY=20MO`) into a one-off event.**
  Older releases can't parse such a rule. The recurrence engine version goes to 4, so the first boot queues the occurrence backfill; it changes no stored dates. No migration.
  ([#3761](https://github.com/The-Verscienta/kiln_cms/pull/3761) · [long form](docs/changelog/v1.16.0.md#yearly-byday-ordinal-rollback))

- **MCP: a project that overrides `config :kiln_cms, :mcp_tools` must add the nine new tool names, or `/mcp` doesn't serve them.**
  No migration; rolling the pin back is safe.
  ([#3774](https://github.com/The-Verscienta/kiln_cms/pull/3774) · [long form](docs/changelog/v1.16.0.md#mcp-tools-override-new-names))

- **Two SFTP destinations on different servers whose paths nest only when case is ignored (`/Backups` and `/backups/kiln`) stop pruning until both trust host keys and pass a Test, or one folder is renamed.**
  Retention's possible-overlap check now ignores case; the save-time overlap check is unchanged. No migration; rolling back is safe.
  ([#3764](https://github.com/The-Verscienta/kiln_cms/pull/3764) · [long form](docs/changelog/v1.16.0.md#sftp-possible-overlap-ignores-case))

- **Two nested SFTP destinations proven to be different servers may need a Test on both rows after upgrading, when either row's last Test was within 30 seconds of the later trust.**
  The tab shows "Press Test on both destinations to let them prune."; the migration adds two nullable columns, and rolling back is safe.
  ([#3764](https://github.com/The-Verscienta/kiln_cms/pull/3764) · [long form](docs/changelog/v1.16.0.md#sftp-distinct-server-proof-upgrade))

- **A plugin's backup destination of kind `webdav` is displaced by Kiln's own WebDAV adapter; delete its destinations and add them again under WebDAV server.**
  No migration; rolling back is safe.
  ([#3775](https://github.com/The-Verscienta/kiln_cms/pull/3775) · [long form](docs/changelog/v1.16.0.md#webdav-reserved-kind-upgrade))

- **IndexNow (#2257): the upgrade adds two tables, `site_index_now` and `index_now_pending`; nothing is sent until a site's admin turns IndexNow on, and only a production deployment submits (`KILN_INDEXNOW=true|false` overrides).**
  Rolling back is safe: an older release ignores both tables.
  ([#2257](https://github.com/The-Verscienta/kiln_cms/issues/2257) · [long form](docs/changelog/v1.16.0.md#indexnow-upgrade))

- **GraphQL: `customFilter` conditions, and `customFilter`/`customWhere` on relationship lists such as `relatedPosts`, now count toward the 200 complexity cap, so a query close to the cap can be refused; pass a smaller `limit:`.**
  ([#2446](https://github.com/The-Verscienta/kiln_cms/issues/2446) · [long form](docs/changelog/v1.16.0.md#graphql-customfilter-complexity-upgrade))

- **Forms: the upgrade adds six nullable columns to `forms` and a `form_retention_settings` table; nothing changes until an admin sets a schedule, an entry limit or a retention.**
  Rolling back is safe, but an older release ignores them: scheduled forms open, limits lift and retention stops. Entries already deleted stay deleted.
  ([#2264](https://github.com/The-Verscienta/kiln_cms/issues/2264) · [#2265](https://github.com/The-Verscienta/kiln_cms/issues/2265) · [long form](docs/changelog/v1.16.0.md#form-schedule-retention-upgrade))

- **Invitations: accepting one raises a member who already holds a lower tier only while its sender is still a standing platform admin; pending invitations whose sender was deleted, erased or demoted now leave the member as they are.**
  No migration. Rolling back is safe; an older release raises on any sender's invitation again, site admins' included.
  ([#2451](https://github.com/The-Verscienta/kiln_cms/issues/2451) · [long form](docs/changelog/v1.16.0.md#invitation-raise-needs-platform-admin-sender))

- **Plugin blocks: `:web` artifacts fired before the upgrade keep their old code-block HTML until each document is re-published or re-fired; run `mix kiln.refire_all` after deploying to update them all (optional).**
  ([#2466](https://github.com/The-Verscienta/kiln_cms/issues/2466) · [long form](docs/changelog/v1.16.0.md#plugin-code-blocks-refire))

- **Backups: empty trash and deleting a form with submissions now run in a new Oban queue, `backup_operations`, after a database backup; a failed backup deletes nothing.**
  An expand-only migration adds a nullable column; let the queue drain before rolling back. `BACKUP_BEFORE_ALLOW_FAILURE`, or `BACKUP_BEFORE_<OP>=false`, restores immediate deletion without a working backup setup.
  ([#2228](https://github.com/The-Verscienta/kiln_cms/issues/2228) · [long form](docs/changelog/v1.16.0.md#backup-before-editor-operations-upgrade))

- **Registrations: a temporary site admin can no longer approve or reject registrations; anyone who relied on a temporary site admin grant to clear the queue needs a standing admin membership, or a standing platform admin.**
  No migration.
  (part of [#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [long form](docs/changelog/v1.16.0.md#registration-standing-admin-upgrade))

- **Backups: if you alerted on `kiln_cms_backups_retention_skipped_count` to catch failed `bin/backup prune` runs, check the command's exit code instead; that alert is now only for a backup's own prune step.**
  ([#3457](https://github.com/The-Verscienta/kiln_cms/issues/3457) · [long form](docs/changelog/v1.16.0.md#retention-skipped-metric-upgrade))

- **robots.txt rules add one table, `site_robots`; run `mix ash.migrate`.**
  Nothing changes until a site's admin saves rules at `/editor/robots-txt`. Rolling the pin back is safe: the older release ignores the table and every site serves allow-all again.
  ([#2469](https://github.com/The-Verscienta/kiln_cms/issues/2469) · [long form](docs/changelog/v1.16.0.md#robots-txt-upgrade))

- **Forms: add page breaks only once every node runs this release; before v1.14.0 a form with a type it doesn't know fails to load, so delete page breaks before rolling back that far.**
  No migration, no env var. v1.14.0 to v1.15.x show a form with page breaks on one page, every answer kept.
  ([#2266](https://github.com/The-Verscienta/kiln_cms/issues/2266) · [long form](docs/changelog/v1.16.0.md#multi-step-forms-upgrade))

- **Upgrading builds 24 indexes `CONCURRENTLY`, some on large tables (`notifications`, `media_items`, `*_versions`); if a build fails, drop the INVALID `…_account_ref_index` it left with `DROP INDEX CONCURRENTLY` and migrate again.**
  Writes are not blocked. Project overlays: `mix ash.codegen --check` reports drift on each `*_versions` table until you run `mix ash.codegen <name>`.
  ([#2526](https://github.com/The-Verscienta/kiln_cms/issues/2526) · [#3009](https://github.com/The-Verscienta/kiln_cms/issues/3009) · [long form](docs/changelog/v1.16.0.md#erasure-account-ref-indexes-upgrade))

- **Backups: your own age-encrypted copies in the backup directory, named like Kiln's backups with `.age` added, now count with their stamp's backup and are pruned with it; move or rename them before upgrading.**
  The plaintext backup beside such a copy keeps its protection (a backup is complete when either copy is whole); `scripts/restore.sh media` refuses a set with `.age` twins, and `scripts/backup.sh verify` fails when the newest stamp holds both. No migration.
  (part of [#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824) and [#2224](https://github.com/The-Verscienta/kiln_cms/issues/2224) · [long form](docs/changelog/v1.16.0.md#backup-age-files-upgrade))

- **Forms: the upgrade adds `form_submissions.limit_email`, builds its index `CONCURRENTLY`, then backfills every stored entry in the migration, in batches of 1,000; the first new node's boot waits for it (estimated, not measured: 1–3 minutes per million entries, plus the index build).**
  Writes are not blocked, and an interrupted run is safe to rerun. Rolling back is safe: entries the older release stores keep no address and are still counted.
  (part of [#3843](https://github.com/The-Verscienta/kiln_cms/issues/3843) · [long form](docs/changelog/v1.16.0.md#form-limit-email-upgrade))

- **Project overlays that set `config :phoenix, :filter_parameters` keep that list unextended: `email` and plugin providers' fields are not masked. Move it to `config :kiln_cms, :filter_parameters`.**
  Until then, boot warns `filter_parameters_kiln` with the entries it misses. No migration.
  (part of [#2508](https://github.com/The-Verscienta/kiln_cms/issues/2508) · part of [#3843](https://github.com/The-Verscienta/kiln_cms/issues/3843) · [long form](docs/changelog/v1.16.0.md#filter-parameters-overlay-upgrade))

- **Backups: upgrading a plugin to one that implements `location/1` (kiln_plugin 1.8) stops pruning its destinations while a destination of another plugin's kind is stored, enabled or not.**
  Plugins without `location/1` behave as before, and no backup is re-sent. No migration; rolling back is safe.
  ([#3118](https://github.com/The-Verscienta/kiln_cms/issues/3118) · [long form](docs/changelog/v1.16.0.md#plugin-location-pruning-upgrade))

- **Billing: the first daily purge deletes every settled provider webhook event older than 30 days; set `KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS`, or `KILN_BILLING_WEBHOOK_PURGE_CRON=false`, before upgrading to keep them longer.**
  Both jobs run on a new Oban queue, `billing_maintenance`, which a deployment with its own `queues:` list must add. The first reconcile runs may cancel memberships whose cancellation was lost. No migration.
  ([#3303](https://github.com/The-Verscienta/kiln_cms/issues/3303) · [#3304](https://github.com/The-Verscienta/kiln_cms/issues/3304) · [long form](docs/changelog/v1.16.0.md#billing-maintenance-upgrade))

- **Custom fields: a rename, delete or reshape is now refused, with nothing changed, when the values stored under it can't be rewritten; while it runs, saves to the records that store the field wait for it.**
  No migration; rolling back is safe.
  ([#3372](https://github.com/The-Verscienta/kiln_cms/issues/3372) · [long form](docs/changelog/v1.16.0.md#field-sync-refused-upgrade))

- **Federation: the upgrade adds one table, `federation_objects`; rolling back past this release leaves re-published documents' suffixed object URLs answering 404.**
  Documents unpublished before the upgrade aren't covered: publish such a document as a new document if it must reach Mastodon.
  ([#3712](https://github.com/The-Verscienta/kiln_cms/issues/3712) · [long form](docs/changelog/v1.16.0.md#federation-objects-upgrade))

- **Upgrading from 1.10 or earlier (form mail) or from 1.11.x or earlier (automation): step through a release from 1.11.0 (form mail) or 1.12.0 (automation) up to 1.15.1 first, and let the `mail` and `default` queues drain there.**
  This release cancels form notification and autoresponder jobs queued before 1.11, and automation jobs queued before 1.12, instead of running them; with a stop-the-world deploy you can instead drain both queues before starting it. Rolling back cannot resend them.
  ([#3445](https://github.com/The-Verscienta/kiln_cms/issues/3445) · [long form](docs/changelog/v1.16.0.md#legacy-job-args-removed-upgrade))

### Breaking

- **Forms: the entries CSV export ends with a new `challenge` column, after `submitted_at`; a script that checks the exact header must add `,challenge`.**
  Scripts that read columns by position or by name keep working.
  (part of [#2503](https://github.com/The-Verscienta/kiln_cms/issues/2503) · [long form](docs/changelog/v1.16.0.md#form-csv-challenge-header))

- **Forms: code that writes a dropdown, radio, checkbox-group or rating field (an overlay or seed calling `create_form_field`/`update_form_field`) gets an `Ash.Error.Invalid` on `default_value` when the default pre-selects nothing; pass an exact option, a whole star count, or no default.**
  No migration. Defaults saved before keep pre-selecting nothing, as before, until someone edits the default, the options, the type or the stars.
  ([#2718](https://github.com/The-Verscienta/kiln_cms/issues/2718) · [long form](docs/changelog/v1.16.0.md#form-field-default-value-422))

### Known issues

- **Editing a group sub-field can drop a default value set through the API.**
  ([#3409](https://github.com/The-Verscienta/kiln_cms/issues/3409) · [long form](docs/changelog/v1.16.0.md#editing-a-group-sub-field-can-drop-a-default-value-set-through-the-api))

- **A page whose parent or grandparent is in the trash can't take child pages
  and is missing from the parent picker.**
  ([#3378](https://github.com/The-Verscienta/kiln_cms/issues/3378) · [long form](docs/changelog/v1.16.0.md#a-page-whose-parent-or-grandparent-is-in-the-trash-cant-take-child-pages-and-is))

- **Purging a media item from the admin data browser (/admin) leaves its files
  in storage.**
  ([#3295](https://github.com/The-Verscienta/kiln_cms/issues/3295) · [long form](docs/changelog/v1.16.0.md#purging-a-media-item-from-the-admin-data-browser-admin-leaves-its-files-in))

- **A section layout row written by a newer release can't be removed after
  rolling back, and blocks saving that field.**
  ([#3293](https://github.com/The-Verscienta/kiln_cms/issues/3293) · [long form](docs/changelog/v1.16.0.md#a-section-layout-row-written-by-a-newer-release-cant-be-removed-after-rolling))

### Added

- **`mix kiln.crypto.check` (on a release, `bin/kiln_cms eval
  'KilnCMS.Release.crypto_check()'`) tests whether the site's edge, Postgres,
  the SMTP relay and each enabled SFTP backup destination accept hybrid
  post-quantum key exchange, and prints a pass/fail table with a fix per
  failure.**
  ([#3820](https://github.com/The-Verscienta/kiln_cms/issues/3820) · [long form](docs/changelog/v1.16.0.md#mix-kilncryptocheck-on-a-release-binkilncms-eval-kilncmsreleasecryptocheck))

- **Security posture: a new installation line, Post-quantum key exchange
  (`core.post_quantum`), says whether connections Kiln opens offer hybrid
  ML-KEM-768 + X25519 over TLS and SSH; each boot logs what this node's crypto
  offers.**
  ([#3818](https://github.com/The-Verscienta/kiln_cms/issues/3818) · [long form](docs/changelog/v1.16.0.md#security-posture-a-new-installation-line-post-quantum-key-exchange))

- **Events: a yearly rule without BYMONTH accepts a BYDAY ordinal up to ±53 (`FREQ=YEARLY;BYDAY=20MO` is every 20th Monday of the year); monthly rules and yearly rules with BYMONTH stay at ±1..5.**
  ([#3761](https://github.com/The-Verscienta/kiln_cms/pull/3761) · [long form](docs/changelog/v1.16.0.md#yearly-byday-ordinals))

- **Events: the editor warns, without blocking the save, when an event's start date isn't one of its recurrence rule's dates, and names the first date the site will show.**
  ([#3761](https://github.com/The-Verscienta/kiln_cms/pull/3761) · [long form](docs/changelog/v1.16.0.md#recurrence-start-warning))

- **An SFTP destination's path may hold letters and digits of any script (`/volume1/Sauvegardes Société`), stored in composed Unicode form (NFC).**
  A folder the server already has in decomposed form is used as it is, with no twin made beside it.
  ([#3764](https://github.com/The-Verscienta/kiln_cms/pull/3764) · [long form](docs/changelog/v1.16.0.md#sftp-unicode-folder-names))

- **MCP: `update_tag` and `update_category` rename a tag or category, live at once; a slug change moves its feed URLs with no redirect.**
  ([#3774](https://github.com/The-Verscienta/kiln_cms/pull/3774) · [long form](docs/changelog/v1.16.0.md#mcp-update-taxonomy))

- **MCP: `read_menus` lists menus as the site serves them, and `read_redirects` lists the site's redirects.**
  ([#3774](https://github.com/The-Verscienta/kiln_cms/pull/3774) · [long form](docs/changelog/v1.16.0.md#mcp-read-menus-redirects))

- **MCP: `read_media` and `search_media` find images and files to attach; uploads still being processed are never listed.**
  ([#3774](https://github.com/The-Verscienta/kiln_cms/pull/3774) · [long form](docs/changelog/v1.16.0.md#mcp-read-media))

- **MCP: `read_page_versions`, `read_post_versions` and `read_entry_versions` list one document's history, newest first, with each write's changes on request.**
  ([#3774](https://github.com/The-Verscienta/kiln_cms/pull/3774) · [long form](docs/changelog/v1.16.0.md#mcp-version-history))

- **Backups can go to a WebDAV server (Nextcloud, ownCloud, a NAS) over HTTPS; `BACKUP_WEBDAV_PRIVATE_HOSTS` opens hosts on your own network.**
  Each file is sent whole and moved into place; an interrupted upload starts over.
  ([#3775](https://github.com/The-Verscienta/kiln_cms/pull/3775) · [long form](docs/changelog/v1.16.0.md#webdav-backup-destination))

- **Backups: a read-only Settings tab (`/editor/backups/settings`, platform admins) shows each `BACKUP_*` setting this server runs with and whether it came from the environment, the default, or a refused value.**
  ([#3782](https://github.com/The-Verscienta/kiln_cms/pull/3782) · [long form](docs/changelog/v1.16.0.md#backup-settings-tab))

- **Backups: a setup page (`/editor/backups/setup`, platform admins) walks a new deployment through a schedule preset, an off-site destination, its Test and the first backup; the Backups tab and the overview link to it while nothing is set up.**
  ([#3783](https://github.com/The-Verscienta/kiln_cms/pull/3783) · [long form](docs/changelog/v1.16.0.md#backup-setup-page))

- **The field editor warns when a new field's machine name is also a built-in column, and says how the API reaches it.**
  ([#2358](https://github.com/The-Verscienta/kiln_cms/issues/2358) · [long form](docs/changelog/v1.16.0.md#builtin-name-warning))

- **IndexNow: a site can tell Bing, Yandex and the other IndexNow engines when a public page is published, changed or taken down (Configure → Outbound → IndexNow, `/editor/indexnow`).**
  ([#2257](https://github.com/The-Verscienta/kiln_cms/issues/2257) · [long form](docs/changelog/v1.16.0.md#indexnow))

- **SEO bulk editor (`/editor/seo`): fix SEO titles, meta descriptions, focus keyphrases and social images across many documents, filtered by locale, status and SEO problem.**
  ([#2259](https://github.com/The-Verscienta/kiln_cms/issues/2259) · [long form](docs/changelog/v1.16.0.md#seo-bulk-editor))

- **Form builder: after renaming a field's machine name, "Rename the key in these N entries too" moves the stored values to the new key; opt-in, never overwrites, recorded in the security log.**
  ([#2344](https://github.com/The-Verscienta/kiln_cms/issues/2344) · [long form](docs/changelog/v1.16.0.md#form-entry-key-rename))

- **Webhook signing-secret rotations are recorded in the site's security log (`webhook_secret_rotated`), never with the secret or the URL.**
  ([#2383](https://github.com/The-Verscienta/kiln_cms/issues/2383) · [long form](docs/changelog/v1.16.0.md#webhook-rotation-security-log))

- **`mix kiln.fields.export --grants` writes custom roles' per-field grants to a `kiln-role-field-grants` document, and `mix kiln.fields.import` applies it, matching roles by name (platform admin only).**
  ([#2439](https://github.com/The-Verscienta/kiln_cms/issues/2439) · [long form](docs/changelog/v1.16.0.md#field-grant-sync))

- **`mix kiln.fields.import --prune-types` archives the admin-defined types the file does not list; a type with entries needs `--allow-data-loss`.**
  ([#2440](https://github.com/The-Verscienta/kiln_cms/issues/2440) · [long form](docs/changelog/v1.16.0.md#field-sync-prune-types))

- **Forms: a form can open and close on a schedule, cap its entries in total or per email address, and show its own message while closed; an inactive form with a message shows it instead of a 404.**
  ([#2264](https://github.com/The-Verscienta/kiln_cms/issues/2264) · [long form](docs/changelog/v1.16.0.md#form-schedule-entry-limits))

- **Forms: entries can be deleted a set number of days after they arrive, per form or as a site default, by a daily job (`KILN_FORM_RETENTION_CRON`); admins can erase a visitor's entries by email address.**
  ([#2265](https://github.com/The-Verscienta/kiln_cms/issues/2265) · [long form](docs/changelog/v1.16.0.md#form-entry-retention))

- **Every content-list export (CSV/JSON) leaves a `content_exported` entry in the site's security log: who, format, type scope, rows sent, columns, whether a private field was among them, and how it ended; never a value or the filter.**
  ([#2377](https://github.com/The-Verscienta/kiln_cms/issues/2377) · [long form](docs/changelog/v1.16.0.md#content-export-audit-trail))

- **Site admins invite editors and viewers to their own site from Registrations (`/editor/registrations`), and resend or revoke that site's invitations below admin with no custom role.**
  A site admin's invite never adds an account, approves a registration or raises a member, and says nothing about whether the address has an account.
  ([#2451](https://github.com/The-Verscienta/kiln_cms/issues/2451) · [long form](docs/changelog/v1.16.0.md#site-admins-invite))

- **Single sign-on accepts a pending invitation for an address with no account: a site's own provider for any invitation to that site, the instance's provider for those a platform admin sent, under invite-only.**
  ([#2450](https://github.com/The-Verscienta/kiln_cms/issues/2450) · [long form](docs/changelog/v1.16.0.md#sso-accepts-invitations))

- **Security log: every accepted invitation is recorded as *Invitation accepted* (`outcome`, `role`, `via`), even when it changed nothing; a direct add that supersedes a pending invitation records *Invitation revoked*.**
  ([#2575](https://github.com/The-Verscienta/kiln_cms/issues/2575) · [long form](docs/changelog/v1.16.0.md#invitation-accepted-event))

- **Headless account recovery and a console "Lift sign-in pause" button: `POST /api/auth/recovery` asks for a password-reset, magic-link or unlock email (202 for every address), and a standing platform admin can lift a member's sign-in pause on `/editor/accounts/:id`, recorded as `sign_in_pause_lifted`.**
  Dropped recovery requests are now Prometheus counters, and the unlock pages and security log explain refusals. No migration; rolling back is safe.
  ([#2511](https://github.com/The-Verscienta/kiln_cms/issues/2511) · [long form](docs/changelog/v1.16.0.md#headless-recovery-and-admin-lift-pause))

- **Security posture: a plugin's check names are read under a deadline and in your language, and a plugin whose checks can't be read shows as one "Could not run" line (`core.plugin_checks_unread`) instead of hanging the page; installation rows set by environment say so; System → Plugins counts security checks.**
  ([#2523](https://github.com/The-Verscienta/kiln_cms/issues/2523) · [long form](docs/changelog/v1.16.0.md#security-posture-follow-ups))

- **The Security posture page points to its JSON endpoint for monitoring, and a non-JSON `Accept` on `GET /api/security/posture` is documented as `406`.**
  ([#2645](https://github.com/The-Verscienta/kiln_cms/issues/2645) · [long form](docs/changelog/v1.16.0.md#security-posture-json-pointer))

- **An overlay can let one of its own update actions write trashed content rows, by adding `change {KilnCMS.CMS.Changes.AllowTrashedWrites, reason: "…"}` to that action.**
  ([#2530](https://github.com/The-Verscienta/kiln_cms/issues/2530) · [long form](docs/changelog/v1.16.0.md#overlay-trashed-writes-opt-out))

- **Empty trash and deleting a form with submissions back up first.**
  Each takes a database backup and holds it until it succeeds; a failed backup deletes nothing. Backups → Settings lists the new settings, and the **Backups before risky operations** posture check covers both operations.
  ([#2228](https://github.com/The-Verscienta/kiln_cms/issues/2228) · [long form](docs/changelog/v1.16.0.md#backup-before-editor-operations))

- **Overview backup strips show the schedule, the last verified backup and the off-site copy, with a quiet line under the grid when all is well.**
  ([#2231](https://github.com/The-Verscienta/kiln_cms/issues/2231) · [long form](docs/changelog/v1.16.0.md#backup-overview-status-facts))

- **A platform admin can reset someone's two-step sign-in when they have lost their authenticator app and every recovery code.**
  In **Accounts**, it removes the app, recovery codes and passkeys, signs them out everywhere and emails them; the admin confirms with their own second factor. A platform admin's own account is reset on the server instead, with `bin/kiln_cms rpc 'KilnCMS.Release.reset_second_factor("…")'`, which tells every platform admin.
  ([#2536](https://github.com/The-Verscienta/kiln_cms/issues/2536) · [#3844](https://github.com/The-Verscienta/kiln_cms/issues/3844) · [long form](docs/changelog/v1.16.0.md#admin-second-factor-reset))

- **System → Plugins ends with a "What these badges mean" link and a pointer to `GET /api/security/plugin-health` for monitors.**
  ([#2567](https://github.com/The-Verscienta/kiln_cms/issues/2567) · [#3140](https://github.com/The-Verscienta/kiln_cms/issues/3140) · [long form](docs/changelog/v1.16.0.md#plugin-health-guide-and-api))

- **`GET /api/security/plugin-health` adds `notices.items[].patched` and
  `integrity.locked`/`integrity.registry`.**
  ([#3138](https://github.com/The-Verscienta/kiln_cms/issues/3138) · [long form](docs/changelog/v1.16.0.md#get-apisecurityplugin-health-adds-noticesitemspatched-and))

- **Backup encryption settings, not applied yet.**
  `BACKUP_ENCRYPTION_KEY` and `BACKUP_ENCRYPTION_RECIPIENT` (and their `_FILE` forms) take an age post-quantum key or recipients. Settings shows each as Set or Not set with its key id. A later release encrypts backups with them.
  ([#2224](https://github.com/The-Verscienta/kiln_cms/issues/2224) · [long form](docs/changelog/v1.16.0.md#backup-encryption-settings))

- **Forms can be split into steps with page breaks: visitors answer one step at a time, and the headless form schema lists the steps.**
  ([#2266](https://github.com/The-Verscienta/kiln_cms/issues/2266) · [long form](docs/changelog/v1.16.0.md#multi-step-forms))

- **robots.txt: a site admin can write per-crawler Allow/Disallow rules and opt out of AI training crawlers, or AI search and assistants too, in one click (Configure → Outbound → robots.txt, `/editor/robots-txt`).**
  ([#2469](https://github.com/The-Verscienta/kiln_cms/issues/2469) · [long form](docs/changelog/v1.16.0.md#robots-txt-rules))

- **The Overview's quiet backup line links to "Finish setting up backups" until the setup page would call the backups protected.**
  ([#3847](https://github.com/The-Verscienta/kiln_cms/issues/3847) · [long form](docs/changelog/v1.16.0.md#overview-backup-setup-link))

- **Forms: the entries CSV export has a last column, `challenge`, with each entry's human-verification outcome (`passed`, `missing`, `wrong_host`, `unavailable`, or empty).**
  (part of [#2503](https://github.com/The-Verscienta/kiln_cms/issues/2503) · [long form](docs/changelog/v1.16.0.md#form-csv-challenge-column))

- **Human verification: with reCAPTCHA, each node logs a warning naming `CHALLENGE_SECRET_KEY` when Google refused every one of at least 20 checks in a 5-minute window, and System shows a selected provider that is missing its site key or secret.**
  `mix kiln.plugins.doctor` fails on a malformed `CHALLENGE_PROVIDER`.
  (part of [#2508](https://github.com/The-Verscienta/kiln_cms/issues/2508) · [long form](docs/changelog/v1.16.0.md#recaptcha-setup-warnings))

- **A signed-in applicant waiting on an unconfirmed address can send themselves a new confirmation email from Your account (`/account`), at most 3 an hour per address.**
  ([#2607](https://github.com/The-Verscienta/kiln_cms/issues/2607) · [long form](docs/changelog/v1.16.0.md#resend-confirmation-email))

- **Plugin health: `POST /api/security/plugin-health/check` lets a monitor fill a node's cold plugin health cache, at most one forced check a minute per node.**
  ([#3136](https://github.com/The-Verscienta/kiln_cms/issues/3136) · [long form](docs/changelog/v1.16.0.md#plugin-health-check-api))

- **Plugin backup destinations can say where they write (`location/1`, kiln_plugin 1.8): overlapping destinations of one plugin kind are refused, edits can't move them, and retention checks them against each other.**
  ([#3118](https://github.com/The-Verscienta/kiln_cms/issues/3118) · [long form](docs/changelog/v1.16.0.md#plugin-backup-destination-location))

- **Forms: the Entries tab warns when Spam holds entries whose human-verification check was completed on a host this deployment doesn't serve, naming `CHALLENGE_HOSTNAMES`; the builder links to the guide and says when visitors must tick a checkbox.**
  (part of [#2503](https://github.com/The-Verscienta/kiln_cms/issues/2503) · part of [#2508](https://github.com/The-Verscienta/kiln_cms/issues/2508) · [long form](docs/changelog/v1.16.0.md#held-entries-wrong-host-notice))

- **Forms: a full, active form's Entries tab offers "Deactivate this form", and changing a scheduled form's time zone says Opens and Closes will move.**
  (part of [#3843](https://github.com/The-Verscienta/kiln_cms/issues/3843) · [long form](docs/changelog/v1.16.0.md#full-form-deactivate))

- **Console: the content list's field filters, field sort and Columns picker offer plugin custom fields whose type's `graphql_kind/1` is a scalar, matched as the core type that kind maps to.**
  ([#3412](https://github.com/The-Verscienta/kiln_cms/issues/3412) · [long form](docs/changelog/v1.16.0.md#content-list-plugin-field-filters))

### Changed

- **The TLS and SSH options of Postgres, mail relays, direct delivery, media
  storage, backups, webhooks and outbound fetches now come from one module,
  `KilnCMS.Crypto.TLS`, ready for a strict post-quantum profile.**
  ([#3821](https://github.com/The-Verscienta/kiln_cms/issues/3821) · [long form](docs/changelog/v1.16.0.md#the-tls-and-ssh-options-of-postgres-mail-relays-direct-delivery-media-storage))

- **A passing SFTP Test records the host key it verified and is dated from its start, and any contact refused for a changed host key blocks pruning on nested SFTP pairs until both pass a Test again.**
  ([#3764](https://github.com/The-Verscienta/kiln_cms/pull/3764) · [long form](docs/changelog/v1.16.0.md#sftp-distinct-server-proof))

- **Record cards: the cap of 10 open cards counts the whole page, across every field with "Let editors edit the related record here", not each field on its own.**
  ([#3769](https://github.com/The-Verscienta/kiln_cms/pull/3769) · [long form](docs/changelog/v1.16.0.md#record-cards-cap-per-page))

- **Record cards: Restore on a version and Reload latest are refused while a card has unsaved edits ("Save or discard the changes to the related records first.").**
  ([#3769](https://github.com/The-Verscienta/kiln_cms/pull/3769) · [long form](docs/changelog/v1.16.0.md#record-cards-restore-reload-refused))

- **Search: `GET /api/search`'s `Server-Timing` times the term-evidence gate as its own `gate` metric, so `fuzzy` no longer includes it; compare `fuzzy` across this upgrade only with `gate` added back.**
  ([#3773](https://github.com/The-Verscienta/kiln_cms/pull/3773) · [long form](docs/changelog/v1.16.0.md#search-gate-server-timing))

- **Search: the alias and compound legs check a row's stored names before unpacking its custom fields (with two or more flagged name fields the check used to run last), and the compound check needs every word of a rewrite; the compound leg no longer finds a record by a searchable name that repeats its SEO fields, excerpt or block text.**
  ([#3773](https://github.com/The-Verscienta/kiln_cms/pull/3773) · [long form](docs/changelog/v1.16.0.md#compound-prefilter-whole-span))

- **Custom-field filters and sorts look up field names in a per-site cache instead of reading the field registry on every request.**
  ([#2357](https://github.com/The-Verscienta/kiln_cms/issues/2357) · [long form](docs/changelog/v1.16.0.md#custom-field-definitions-cached))

- **The change feed's relay paces its local fan-out (1,000 subscribers at a time, 1 ms apart), so a publish to a site with thousands of feed subscribers no longer waits behind them in the schedulers.**
  ([#2083](https://github.com/The-Verscienta/kiln_cms/issues/2083) · [long form](docs/changelog/v1.16.0.md#feed-relay-paced-fan-out))

- **Settling a shared-inbox federation delivery no longer scans the site's follower list: `federation_followers` gets indexes on `(org_id, shared_inbox_uri)` and `(org_id, inbox_uri)`, built concurrently.**
  ([#3187](https://github.com/The-Verscienta/kiln_cms/issues/3187) · [long form](docs/changelog/v1.16.0.md#federation-follower-inbox-indexes))

- **Role display: the Team page drops the redundant *Site admin* badge, the Temporary role panel no longer repeats the header, a membership-less account shows its tier "On the default site", and the Standing role filter says it ignores temporary grants.**
  ([#2364](https://github.com/The-Verscienta/kiln_cms/issues/2364) · [long form](docs/changelog/v1.16.0.md#role-display-polish))

- **Sign-up, password-reset and invitation forms say a password found in a public breach may be flagged or refused, and the Password policy page disables its controls while `BREACHED_PASSWORD_CHECK=false`.**
  ([#2410](https://github.com/The-Verscienta/kiln_cms/issues/2410) · [long form](docs/changelog/v1.16.0.md#breached-password-hints))

- **The form builder warns, under the Slug and in the save message, that changing an active form's slug breaks links and embeds that use the old address.**
  ([#2339](https://github.com/The-Verscienta/kiln_cms/issues/2339) · [long form](docs/changelog/v1.16.0.md#form-slug-change-warning))

- **GraphQL: each `customFilter` key, at the top level or inside an `_or`/`_and`/`_not` group, adds 5 to a query's complexity, as `customWhere` conditions do; filters on relationship lists are priced per parent row.**
  ([#2446](https://github.com/The-Verscienta/kiln_cms/issues/2446) · [long form](docs/changelog/v1.16.0.md#graphql-customfilter-complexity))

- **Invitations: each person can send 30 invitations an hour (sends and resends, any addresses), platform admins included; `invitation_sender_budget` on `KilnCMS.Accounts.AccountThrottle` changes it.**
  ([#2451](https://github.com/The-Verscienta/kiln_cms/issues/2451) · [long form](docs/changelog/v1.16.0.md#invitation-sender-budget))

- **A release's "Unpublish on go-live" reads as a request ("Ask an admin to unpublish on go-live") for an editor who may not publish, and Team → Publishing says the switch also decides who takes content down.**
  ([#2474](https://github.com/The-Verscienta/kiln_cms/issues/2474) · [long form](docs/changelog/v1.16.0.md#takedown-copy-2474))

- **Form retention deletes in batches of 1,000 and records one event per form per run; a full form keeps an entry in spam instead of going past Maximum entries.**
  With `KILN_FORM_RETENTION_CRON=false` the console no longer shows deletion dates; Learn more links on the form retention, availability and erasure settings. Decision record ADR 0110.
  ([#3813](https://github.com/The-Verscienta/kiln_cms/issues/3813) · [#2265](https://github.com/The-Verscienta/kiln_cms/issues/2265) · [long form](docs/changelog/v1.16.0.md#form-retention-follow-ups))

- **Plugin health says only what was checked: a "Not checked" badge when plugin checks are off, honest posture wording with the notices feed off, and a Plugins state line that names `KILN_SECURITY_NOTICES_URL`.**
  ([#2567](https://github.com/The-Verscienta/kiln_cms/issues/2567) · [long form](docs/changelog/v1.16.0.md#plugin-health-not-checked))

- **`bin/backup prune` now lists what each prunable destination would delete, and a failed prune report no longer counts as a skipped retention pass.**
  ([#3456](https://github.com/The-Verscienta/kiln_cms/issues/3456) · [#3457](https://github.com/The-Verscienta/kiln_cms/issues/3457) · [#3459](https://github.com/The-Verscienta/kiln_cms/issues/3459) · [long form](docs/changelog/v1.16.0.md#backup-prune-destination-plan))

- **Bot budgets: `meta-externalfetcher`, `DuckAssistBot` and `MistralAI-User` are now AI crawlers; DuckAssistBot goes from 150 to 300 requests a minute by default, and the other two (browsers before) now follow a site's AI crawlers (%).**
  ([#2469](https://github.com/The-Verscienta/kiln_cms/issues/2469) · [long form](docs/changelog/v1.16.0.md#ai-crawler-class-2469))

- **`bin/backup prune` runs up to four destination dry runs at a time under one 10-minute deadline; a destination still going at the deadline reports `timed_out`, one that crashes reports `crashed`.**
  ([#3845](https://github.com/The-Verscienta/kiln_cms/issues/3845) · [long form](docs/changelog/v1.16.0.md#backup-prune-concurrent-dry-runs))

- **The Backups page lists the editor operations waiting on a backup across
  every site.**
  ([#3839](https://github.com/The-Verscienta/kiln_cms/issues/3839))

- **The held-backup warning names editor operations as well as schedules.**
  ([#3839](https://github.com/The-Verscienta/kiln_cms/issues/3839))

- **System → Plugins and `mix kiln.plugins.list` say "couldn't be read" for a plugin whose security checks, or whole manifest, didn't answer in time or failed, instead of showing it as contributing nothing.**
  Every plugin callback they read is now bounded, and so are the doctor's plugin names.
  ([#3846](https://github.com/The-Verscienta/kiln_cms/issues/3846) · [long form](docs/changelog/v1.16.0.md#plugin-unread-markers))

- **Rejecting a registration that erases the account no longer scans every table that references users while the account is locked: each column the erasure check reads, and `newsletter_subscribers.user_id`, now has its own index, built concurrently on upgrade.**
  ([#2526](https://github.com/The-Verscienta/kiln_cms/issues/2526) · [#3009](https://github.com/The-Verscienta/kiln_cms/issues/3009) · [long form](docs/changelog/v1.16.0.md#erasure-account-ref-indexes))

- **The form builder's autoresponder refusals are now in the admin's language, and the Confirmations tab says what renaming or deleting a field does to its tokens.**
  ([#2561](https://github.com/The-Verscienta/kiln_cms/issues/2561) · [long form](docs/changelog/v1.16.0.md#autoresponder-refusals-translated))

- **Branding: a refused value now shows its message under its own field, the X username is checked as you type, and a warning appears when Code injection already adds a `twitter:site` tag.**
  ([#2581](https://github.com/The-Verscienta/kiln_cms/issues/2581) · [long form](docs/changelog/v1.16.0.md#branding-errors-on-fields))

- **The revision-restore API's `409` now says what state the document is in (`meta.current_state`), and the editor says plainly when a restore was refused because the content changed.**
  ([#2618](https://github.com/The-Verscienta/kiln_cms/issues/2618) · [long form](docs/changelog/v1.16.0.md#restore-conflict-current-state))

- **Backups: every reader now recognises age-encrypted backup files (`kiln-db-<stamp>.dump.age`, `….tar.gz.age`): History, retention, the cron prune, Verify and the restore checks. Nothing encrypts yet.**
  (part of [#3824](https://github.com/The-Verscienta/kiln_cms/issues/3824) and [#2224](https://github.com/The-Verscienta/kiln_cms/issues/2224) · [long form](docs/changelog/v1.16.0.md#backup-age-files-recognised))

- **Forms: the per-address entry limit counts each entry under the address stored when it arrived, read from an index instead of every entry's data; changing a form's fields no longer moves old entries to another address.**
  (part of [#3843](https://github.com/The-Verscienta/kiln_cms/issues/3843) · [long form](docs/changelog/v1.16.0.md#form-limit-email-stored))

- **Kiln's request-log filter list is now `config :kiln_cms, :filter_parameters`, compiled into Phoenix's key at boot, so a plugin human-verification provider's own token field is filtered too.**
  (part of [#2508](https://github.com/The-Verscienta/kiln_cms/issues/2508) · [long form](docs/changelog/v1.16.0.md#filter-parameters-plugin-fields))

- **Request and LiveView logs mask every parameter whose name contains `email` (a substring match, so `notify_emails` and `user[email]` too).**
  (part of [#3843](https://github.com/The-Verscienta/kiln_cms/issues/3843) · [long form](docs/changelog/v1.16.0.md#filter-parameters-email))

- **Console flashes name a refused field by its label, in the admin's language, then its own message, without Ash's `Invalid value provided for <field>:` prefix or its `Value: …` line.**
  ([#3859](https://github.com/The-Verscienta/kiln_cms/issues/3859) · [long form](docs/changelog/v1.16.0.md#console-flash-no-ash-prefix))

- **Reordering a form's fields or duplicating a form clears the site's cached delivery pages once, not once per field.**
  (part of [#2503](https://github.com/The-Verscienta/kiln_cms/issues/2503) · [long form](docs/changelog/v1.16.0.md#form-cache-bust-once))

- **The image build takes `KILN_FETCH_ATTEMPTS` and `KILN_FETCH_BACKOFF` as build args to tune its download retries, and CI shows each retried download as an annotation.**
  ([#2805](https://github.com/The-Verscienta/kiln_cms/issues/2805) · [long form](docs/changelog/v1.16.0.md#image-fetch-build-args))

- **Form notification and autoresponder jobs queued by a release before 1.11, and automation jobs queued before 1.12, are now cancelled instead of run: their old job shape is no longer read. A cancelled form mail job is listed as a delivery failure on `/editor/mail`.**
  ([#3445](https://github.com/The-Verscienta/kiln_cms/issues/3445) · [long form](docs/changelog/v1.16.0.md#legacy-job-args-removed))

### Fixed

- **A relationship filter for no references (`count` 0, `lte 0`, `lt 1`) is fast
  again: since the Ash 3.42 upgrade it took about four times as long, and is now
  an index probe like `has_none`.**
  ([#3870](https://github.com/The-Verscienta/kiln_cms/issues/3870) · [long form](docs/changelog/v1.16.0.md#a-relationship-filter-for-no-references-count-0-lte-0-lt-1-is-fast-again-since))

- **Erasing an account now fails, and can be retried, when billing cannot redact
  the user from the membership event trail. Before, a lost system-actor grant
  left their id on those events and the erasure still reported success.**
  ([#3869](https://github.com/The-Verscienta/kiln_cms/issues/3869))

- **Search: a query word is split into a name only when one title or flagged name holds the parts side by side, so ordinary words on a pinyin catalog (`huang` → `hua ng`, `pain` → `pa in`) no longer run the compound leg.**
  ([#3779](https://github.com/The-Verscienta/kiln_cms/pull/3779) · [long form](docs/changelog/v1.16.0.md#name-terms-split-needs-one-name))

- **After a record card stops a save or publish, text waiting to be autosaved on the page is autosaved again instead of waiting for the next keystroke.**
  ([#3769](https://github.com/The-Verscienta/kiln_cms/pull/3769) · [long form](docs/changelog/v1.16.0.md#record-cards-autosave-after-stopped-cascade))

- **Webhook row buttons on /editor/webhooks now name the endpoint they act on, so screen-reader users can tell rows apart.**
  ([#2331](https://github.com/The-Verscienta/kiln_cms/issues/2331) · [long form](docs/changelog/v1.16.0.md#webhook-row-action-names))

- **A Copy button now says when the browser refuses the copy, and selects the text so you can copy it by hand.**
  ([#2348](https://github.com/The-Verscienta/kiln_cms/issues/2348) · [long form](docs/changelog/v1.16.0.md#clipboard-copy-refused))

- **Without JavaScript, requesting a magic link no longer shows a server error, and the magic-link email box has `autocomplete="email"`.**
  ([#2684](https://github.com/The-Verscienta/kiln_cms/issues/2684) · [#2388](https://github.com/The-Verscienta/kiln_cms/issues/2388) · [long form](docs/changelog/v1.16.0.md#magic-link-no-js-and-autocomplete))

- **Federation sends a Follow's Accept to the follower's own inbox, not its sharedInbox.**
  ([#3186](https://github.com/The-Verscienta/kiln_cms/issues/3186) · [long form](docs/changelog/v1.16.0.md#federation-accept-personal-inbox))

- **Record cards: a stopped save says how many related records were saved, autosave waits for the cards, an unopened card no longer stalls Save, the parent saves what was typed meanwhile, and a refused dropdown change snaps back.**
  ([#3247](https://github.com/The-Verscienta/kiln_cms/issues/3247) · [#3248](https://github.com/The-Verscienta/kiln_cms/issues/3248) · [#3249](https://github.com/The-Verscienta/kiln_cms/issues/3249) · [#3250](https://github.com/The-Verscienta/kiln_cms/issues/3250) · [#3253](https://github.com/The-Verscienta/kiln_cms/issues/3253) · [long form](docs/changelog/v1.16.0.md#record-card-cascade-fixes))

- **Error pages under the token preview, embedded forms and the API explorer now follow the visitor's light or dark theme.**
  ([#3267](https://github.com/The-Verscienta/kiln_cms/issues/3267) · [long form](docs/changelog/v1.16.0.md#error-page-theme-nonce))

- **The `ImageTransform` and `Provenance.Settings` docs, the `KILN_IMAGE_TRANSFORM_KEY` comment and its env-var row now describe the code as it is.**
  ([#3698](https://github.com/The-Verscienta/kiln_cms/issues/3698) · [long form](docs/changelog/v1.16.0.md#image-transform-docs-current))

- **Webhook endpoint update, delete and secret rotation refuse an endpoint outside the request's site in builds compiled without strict tenancy; releases were not affected.**
  ([#2385](https://github.com/The-Verscienta/kiln_cms/issues/2385) · [long form](docs/changelog/v1.16.0.md#webhook-endpoint-request-org))

- **Editing a custom role inside a transaction that rolls back (a field-grants dry run) no longer signs its members out; the sign-out waits for the commit.**
  ([#2439](https://github.com/The-Verscienta/kiln_cms/issues/2439) · [long form](docs/changelog/v1.16.0.md#role-eviction-after-commit))

- **Code blocks inside plugin blocks are reachable from the keyboard: a `<pre>` in a plugin block's page HTML and fired `:web` artifact gets `tabindex="0"`, `role="group"` and a translated `aria-label`, as Kiln's own code blocks do.**
  ([#2466](https://github.com/The-Verscienta/kiln_cms/issues/2466) · [long form](docs/changelog/v1.16.0.md#plugin-code-blocks-focusable))

- **A sign-in unlock link no longer gets used up while the account stays paused: the pause is lifted before the link is spent, and if the lift fails the page asks the person to try again.**
  ([#2511](https://github.com/The-Verscienta/kiln_cms/issues/2511) · [long form](docs/changelog/v1.16.0.md#unlock-link-lifts-before-it-is-spent))

- **CI: the required `Compile, lint, scan & test` check fails with the shard's name when GitHub never schedules a test shard, and says to re-run the whole workflow (`gh run rerun <id>`, not "Re-run failed jobs").**
  ([#2525](https://github.com/The-Verscienta/kiln_cms/issues/2525) · [long form](docs/changelog/v1.16.0.md#ci-missing-shard-gate-2525))

- **The Backups page hides the server's paths while the console shares an origin.**
  ([#3781](https://github.com/The-Verscienta/kiln_cms/issues/3781) · [long form](docs/changelog/v1.16.0.md#backup-history-paths-hidden))

- **Backups Settings tab notes "Off while in-app backups are off" on Back up before migrations.**
  ([#3780](https://github.com/The-Verscienta/kiln_cms/issues/3780) · [long form](docs/changelog/v1.16.0.md#backup-before-migrate-off-note))

- **Deciding registrations now takes a standing site admin, and pre-set audiences show on the queue and stop an erasure.**
  (part of [#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515) · [#3396](https://github.com/The-Verscienta/kiln_cms/issues/3396) · [#3397](https://github.com/The-Verscienta/kiln_cms/issues/3397) · [long form](docs/changelog/v1.16.0.md#registration-standing-admin-decides))

- **`mix kiln.plugins.doctor`, System's plugin list and `mix kiln.plugins.list` no longer hang on a plugin whose `security_checks/0`, or a check's `title/0`, blocks.**
  It is cut off after 1 s, logged once, and reported by the doctor.
  ([#3812](https://github.com/The-Verscienta/kiln_cms/issues/3812) · [long form](docs/changelog/v1.16.0.md#plugin-metadata-reads-bounded))

- **`bin/backup preflight --json` now prints a JSON error (`core_limit`) on stdout when it can't turn off core files, and an unknown run id's `not_found` message names the id.**
  ([#3561](https://github.com/The-Verscienta/kiln_cms/issues/3561) · [long form](docs/changelog/v1.16.0.md#backup-preflight-json-core-limit))

- **A form whose delete job was killed (a deploy, its time limit) before it deleted is opened again at the next backup hold sweep, and the Forms or Trash page says so.**
  ([#3840](https://github.com/The-Verscienta/kiln_cms/issues/3840) · [long form](docs/changelog/v1.16.0.md#killed-operation-job-reopens-form))

- **The pre-migrate boot log keeps a redacted detail for a failure it has no
  sentence for.**
  ([#3842](https://github.com/The-Verscienta/kiln_cms/issues/3842))

- **A dropdown, radio, checkbox-group or rating field's default value that would pre-select nothing is now refused, as is an options, type or stars change that would leave it so; defaults saved by older releases are flagged in the builder and left off copies.**
  ([#2718](https://github.com/The-Verscienta/kiln_cms/issues/2718) · [long form](docs/changelog/v1.16.0.md#form-default-value-must-match))

- **The content editor's reference dropdown re-reads its list when you open it, so records added or deleted since the editor loaded show up or drop out without a reload, and titles sort A–Z regardless of case.**
  ([#2675](https://github.com/The-Verscienta/kiln_cms/issues/2675) · [long form](docs/changelog/v1.16.0.md#reference-dropdown-refresh))

- **A `KILN_*_CRON` variable set to `FALSE`, `Off`, `No` or another off-spelling in any case now turns that schedule off instead of warning that it is not a valid cron expression.**
  ([#2790](https://github.com/The-Verscienta/kiln_cms/issues/2790) · [long form](docs/changelog/v1.16.0.md#cron-off-spellings-any-case))

- **A form whose retention prune raises no longer stops the daily form retention run for every form and site after it; it is logged and counted as failed, and the run retries.**
  (part of [#3843](https://github.com/The-Verscienta/kiln_cms/issues/3843) · [long form](docs/changelog/v1.16.0.md#form-retention-skips-raising-form))

- **Add or invite no longer lowers an account with no membership that holds a legacy editor or admin role: a lower pick keeps the legacy tier and says so. Approving a registration is confirmed never to lower one.**
  ([#3178](https://github.com/The-Verscienta/kiln_cms/issues/3178) · [#3179](https://github.com/The-Verscienta/kiln_cms/issues/3179) · [long form](docs/changelog/v1.16.0.md#legacy-tier-add-kept))

- **An idle editor tab can no longer overwrite a co-editor's save through the field you were last in or an edit still on its way to the server.**
  ([#3284](https://github.com/The-Verscienta/kiln_cms/issues/3284) · [long form](docs/changelog/v1.16.0.md#editor-idle-tab-overwrite))

- **Billing deletes settled provider webhook events, which hold customers' names and email addresses, 30 days after they were received (`KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS`, at least 7).**
  ([#3303](https://github.com/The-Verscienta/kiln_cms/issues/3303) · [long form](docs/changelog/v1.16.0.md#billing-webhook-event-retention))

- **An hourly reconcile repairs paid memberships whose provider events were lost, by asking the payment provider for the subscription's current state.**
  ([#3304](https://github.com/The-Verscienta/kiln_cms/issues/3304) · [long form](docs/changelog/v1.16.0.md#billing-membership-reconcile))

- **A content save made while a custom field rename, delete or reshape is rewriting stored values no longer drops the field's value.**
  ([#3372](https://github.com/The-Verscienta/kiln_cms/issues/3372) · [long form](docs/changelog/v1.16.0.md#field-sync-in-transaction))

- **A document published, unpublished and published again now reaches its Mastodon followers: the new `Create` names a new object id, `/ap/object/<id>/<suffix>`.**
  ([#3712](https://github.com/The-Verscienta/kiln_cms/issues/3712) · [long form](docs/changelog/v1.16.0.md#federation-republish-object-id))

- **Custom fields: deleting or retyping any field re-fires its type, so a published page stops serving a deleted field's value.**
  Before, only flagged fields (searchable, deliver_llm, plain, portable, bylines, private, fallback) re-fired on delete; an ordinary field's value stayed in already-fired artifacts until each document fired again. No migration.
  ([#3416](https://github.com/The-Verscienta/kiln_cms/issues/3416) · [long form](docs/changelog/v1.16.0.md#field-delete-retype-refires))

- **Custom fields: coercion errors are translated, so a French or Spanish list error says "élément 2"/"elemento 2" for a type error as it already did for a rule error.**
  English wording unchanged.
  ([#3324](https://github.com/The-Verscienta/kiln_cms/issues/3324) · [long form](docs/changelog/v1.16.0.md#custom-field-errors-translated))

- **Visual editing: FAQ items, how-to steps, gallery captions and alt text, and accordion panels are click-to-edit in an annotated preview.**
  ([#3384](https://github.com/The-Verscienta/kiln_cms/issues/3384) · [long form](docs/changelog/v1.16.0.md#visual-editing-item-lists))

- **Visual editing: a link with no `locale=` to a slug that exists in one language only opens it in the in-context editor.**
  ([#3370](https://github.com/The-Verscienta/kiln_cms/issues/3370) · [long form](docs/changelog/v1.16.0.md#in-context-editor-single-locale-slug))

- **An open Calendar now redraws when a content release is scheduled, moved, started, published, failed, rolled back, archived, renamed or deleted, and when a page is trashed or restored.**
  ([#3442](https://github.com/The-Verscienta/kiln_cms/issues/3442) · [long form](docs/changelog/v1.16.0.md#calendar-follows-releases-and-trash))

### Security

- **On a multi-node deployment, a custom field made private stayed readable to anonymous readers on the other nodes for up to 5 minutes (GHSA-468h-254h-6hqr, low).**
  A field or type write now clears the site's cached private-field set, and the rest of the type registry, on every node, not only the one that took the write. Single-node installs were not affected. No migration.
  ([#3873](https://github.com/The-Verscienta/kiln_cms/pull/3873) · [long form](docs/changelog/v1.16.0.md#private-field-cluster-bust))

- **`postgrex` moves to 0.23.1: 0.23.0 was retired on Hex for a security issue
  in SCRAM authentication.**
  ([#3871](https://github.com/The-Verscienta/kiln_cms/issues/3871) · [long form](docs/changelog/v1.16.0.md#postgrex-moves-to-0231-0230-was-retired-on-hex-for-a-security-issue-in-scram))

- **A production boot warns when `SECRET_KEY_BASE` looks weak: a value committed
  in `config/dev.exs` or `config/test.exs`, under 64 bytes, under about 256 bits
  for its characters, or repeating itself.**
  ([#3827](https://github.com/The-Verscienta/kiln_cms/issues/3827) · [long form](docs/changelog/v1.16.0.md#a-production-boot-warns-when-secretkeybase-looks-weak-a-value-committed-in))

- **`mint` (the HTTP client under Req and Finch) moves to 1.12.0 for six
  advisories: a `partial_chain` handler that skipped the hostname check when the
  trust store holds an end-entity certificate (EEF-CVE-2026-144982, critical),
  HTTP/2 CONTINUATION fragments exhausting client memory (EEF-CVE-2026-140329,
  high), and four medium ones (EEF-CVE-2026-134902, -142018, -143856,
  -144881).**
  ([#3836](https://github.com/The-Verscienta/kiln_cms/issues/3836) · [long form](docs/changelog/v1.16.0.md#mint-the-http-client-under-req-and-finch-moves-to-1120-for-six-advisories-a))

- **`ash` 3.42.1, `ash_admin` 1.5.2, `ash_authentication` 5.0.0-rc.22,
  `ash_graphql` 1.13.2 and `phoenix_live_view` 1.2.17 for fifteen advisories,
  five high: ash GHSA-9hqh-w9xc-xhr6, -845f-ww94-j6c2, -rw7p-3f98-6cgj,
  -x2qv-hgrp-f2hh, -rgqh-jxx7-cpm4, -qmj4-g995-rwcp, -59wq-hgrm-hw43,
  -c3h7-r97r-rr2p, -28p3-7gcj-rvg4, -q2gj-7mqc-xjm9; ash_admin
  GHSA-w5m5-j8c3-86gh; ash_authentication GHSA-7pf8-qvv7-crw7; ash_graphql
  GHSA-j7wg-rpxf-4prp; phoenix_live_view GHSA-2q9v-377w-w77r, -f9gv-6744-g3xg.**
  ([#3868](https://github.com/The-Verscienta/kiln_cms/issues/3868) · [long form](docs/changelog/v1.16.0.md#ash-3421-ashadmin-152-ashauthentication-500-rc22-ashgraphql-1132-and))

- **The release image offers post-quantum key exchange: its builder moves to
  Debian trixie (OpenSSL 3.5), so connections to Postgres, storage, webhooks,
  mail, SSO and SFTP offer hybrid ML-KEM-768 + X25519 first.**
  ([#3817](https://github.com/The-Verscienta/kiln_cms/issues/3817) · [long form](docs/changelog/v1.16.0.md#the-release-image-offers-post-quantum-key-exchange-its-builder-moves-to-debian))

- **`decimal` moves to 3.2.1 for EEF-CVE-2026-137152 (GHSA-qmqp-j3wm-3563,
  medium): `Decimal.parse/1` on a long run of fraction zeros could raise or
  exhaust CPU.**
  ([#3794](https://github.com/The-Verscienta/kiln_cms/issues/3794) · [long form](docs/changelog/v1.16.0.md#decimal-moves-to-321-for-eef-cve-2026-137152-ghsa-qmqp-j3wm-3563-medium))

- **`hpax` (HTTP/2 header compression, used by Bandit and Mint) moves to 1.1.1
  for three medium advisories: never-indexed header values leaking through block
  size (EEF-CVE-2026-129527), encoding cost that grows with a peer-chosen table
  size (EEF-CVE-2026-139970), and table entries holding whole socket reads in
  memory (EEF-CVE-2026-144493).**
  ([#3808](https://github.com/The-Verscienta/kiln_cms/issues/3808) · [long form](docs/changelog/v1.16.0.md#hpax-http2-header-compression-used-by-bandit-and-mint-moves-to-111-for-three))

- **Newsletter sign-up no longer re-mails the confirmation link without limit: each address gets at most one confirmation mail per ten minutes and three a day, per site.**
  A sign-up inside the cooldown still succeeds and sees the same page; an admin's add at Editor → Newsletter is exempt.
  ([#2500](https://github.com/The-Verscienta/kiln_cms/issues/2500) · [long form](docs/changelog/v1.16.0.md#newsletter-confirmation-cooldown))

- **The astro-blog example forces `css-what` 8.1.0 for three medium advisories
  (GHSA-4x64-245j-54h4, GHSA-2xp8-p559-r942, GHSA-9j36-46c5-8qff): CSS injection
  through re-emitted selector delimiters, and stack overflows on deeply nested
  selectors.**
  ([#3831](https://github.com/The-Verscienta/kiln_cms/issues/3831) · [long form](docs/changelog/v1.16.0.md#the-astro-blog-example-forces-css-what-810-for-three-medium-advisories-ghsa))

## [1.15.1] - 2026-12-10

Long form: [docs/changelog/v1.15.1.md](docs/changelog/v1.15.1.md) —
the 1.15.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

A fixes release: it closes 26 of the 1.15.0 known issues and refreshes every dependency that can move. It carries one additive migration (a `former_names` column on field definitions, #3371), which a 1.15.0 node ignores. What's new in 1.15 and which known issues are now fixed: [docs/whats-new/v1.15.md](docs/whats-new/v1.15.md).

### Upgrade notes

- **Multi-site installs: run `mix kiln.org_domains` once after upgrading, and `--fix` if it lists any site, so a custom domain saved with capital letters starts resolving.**
  New saves are stored in lower case; rows saved before are only reported (Kiln also warns at boot). No migration; rolling back is safe.
  ([#3741](https://github.com/The-Verscienta/kiln_cms/pull/3741) · [long form](docs/changelog/v1.15.1.md#custom-domain-lowercase-upgrade))

### Breaking

- **Kiln refuses to boot on a system libvips older than 8.13, which cannot block libvips' untrusted loaders.**
  Affects only builds linked against the host's libvips; the Docker image and a default build bundle 8.18. Upgrade libvips first.
  ([#3728](https://github.com/The-Verscienta/kiln_cms/pull/3728) · [long form](docs/changelog/v1.15.1.md#libvips-minimum-8-13))

- **Prometheus histogram bucket labels are no longer rounded: `le="1.222222"` is now `le="1.2222222222222223"`.**
  A dashboard or alert that selects one bucket by its label string must use the new one; `histogram_quantile` is unaffected.
  ([#3723](https://github.com/The-Verscienta/kiln_cms/pull/3723) · [long form](docs/changelog/v1.15.1.md#prometheus-le-unrounded))

### Known issues

- **A document published, unpublished and published again doesn't reach its
  Mastodon followers.** **Fixed in the next release** for documents unpublished after the upgrade (#3712).
  ([#3712](https://github.com/The-Verscienta/kiln_cms/issues/3712) · [long form](docs/changelog/v1.15.1.md#a-document-published-unpublished-and-published-again-doesnt-reach-its-mastodon))

### Changed

- **`mix kiln.changelog --condense` leaves every release that has a `vX.Y.Z` tag
  exactly as written, archive included, and condenses only Unreleased and the
  release being cut.**
  ([#3653](https://github.com/The-Verscienta/kiln_cms/issues/3653) · [long form](docs/changelog/v1.15.1.md#mix-kilnchangelog---condense-leaves-every-release-that-has-a-vxyz-tag-exactly))

- **Dependency refresh: every Elixir and JS dependency that can move does, including `sentry` 14, `peep` 6, `image` 1.0, `y_ex` 0.14, `phoenix_live_dashboard` 0.9 and `postgrex` 0.23; Prometheus histograms now export unrounded `le` bucket labels.**
  A dashboard or alert that selects one `le` value by its old six-decimal string (`le="1.222222"`) must use the new one; `histogram_quantile` is unaffected. `bcrypt_elixir` 4, `gettext` 1.1 and EXLA 1.1 are held, with the reason beside each in `mix.exs`. No migration, config or API change.
  ([#3723](https://github.com/The-Verscienta/kiln_cms/pull/3723) · [long form](docs/changelog/v1.15.1.md#dependency-refresh-2026-12))

- **CI: a Markdown warning in `.github/SECURITY.md` now fails the security-page publisher, dry run included, naming the file, line and warning.**
  It used to print the warning and publish anyway, so a stray `]` or unclosed fence could garble the /security page. Advisory bodies, guides and release notes still only log warnings.
  ([#3714](https://github.com/The-Verscienta/kiln_cms/pull/3714) · [long form](docs/changelog/v1.15.1.md#security-md-warnings-fail))

- **Core Oban workers whose `timeout/1` reads its job now declare a
  `max_timeout_ms/0` ceiling, and the test suite checks that ceiling, not an
  empty-job sample, against `Oban.Lifeline`'s rescue window.**
  ([#3732](https://github.com/The-Verscienta/kiln_cms/issues/3732) · [long form](docs/changelog/v1.15.1.md#core-oban-workers-whose-timeout1-reads-its-job-now-declare-a-maxtimeoutms0))

### Fixed

- **Move to trash, the severity question's Publish and the lost-update panel's
  Publish save unsaved related-record cards first.**
  ([#3256](https://github.com/The-Verscienta/kiln_cms/issues/3256) · [long form](docs/changelog/v1.15.1.md#move-to-trash-the-severity-questions-publish-and-the-lost-update-panels-publish))

- **After a form entry is stored, a failed or slow read no longer shows the visitor an error page or a timeout.**
  An embed's thank-you page whose framing policy can't be read is shown with framing closed to other sites, and the redirect check has a 2-second overall limit; either way the visitor sees the success message.
  ([#3748](https://github.com/The-Verscienta/kiln_cms/pull/3748) · [long form](docs/changelog/v1.15.1.md#forms-after-save-reads))

- **Restoring a version saved before a custom field was renamed keeps that field's value.**
  A field definition now remembers its former names, and a version restore or release rollback moves a value stored under one to the field's current name instead of dropping it. v1.15.0 shipped this as a known issue.
  ([#3371](https://github.com/The-Verscienta/kiln_cms/issues/3371) · [long form](docs/changelog/v1.15.1.md#restore-renamed-field))

- **Importing a Kiln export copies its body images onto the new site instead of
  leaving them loading from the old one.**
  ([#3749](https://github.com/The-Verscienta/kiln_cms/issues/3749) · [long form](docs/changelog/v1.15.1.md#importing-a-kiln-export-copies-its-body-images-onto-the-new-site-instead-of))

- **A site's custom domain saved with capital letters now resolves on that domain.**
  It is stored in lower case on create and update; before, requests fell back to the default site, or were refused under strict host matching. v1.15.0 shipped this as a known issue.
  ([#3741](https://github.com/The-Verscienta/kiln_cms/pull/3741) · [long form](docs/changelog/v1.15.1.md#custom-domain-lowercase))

- **HTML import keeps the text beside an image inside a link.**
  A paragraph whose one link held an image and words, or two images, was lifted into an image block and the rest dropped; it now stays prose, with each image inline as its alt text. v1.15.0 shipped this as a known issue.
  ([#3742](https://github.com/The-Verscienta/kiln_cms/pull/3742) · [long form](docs/changelog/v1.15.1.md#html-import-linked-image-text))

- **A generated provenance key that `SECRET_KEY_BASE` no longer opens is logged
  and shown on the console, not just left unsigned.**
  ([#3740](https://github.com/The-Verscienta/kiln_cms/issues/3740) · [long form](docs/changelog/v1.15.1.md#a-generated-provenance-key-that-secretkeybase-no-longer-opens-is-logged-and))

- **On a slow hex.pm, plugin checks no longer leave the same plugins at the end
  of the list Unknown every time.**
  ([#3747](https://github.com/The-Verscienta/kiln_cms/issues/3747) · [long form](docs/changelog/v1.15.1.md#on-a-slow-hexpm-plugin-checks-no-longer-leave-the-same-plugins-at-the-end-of))

- **With semantic search on, a long document matched by some of the search terms is no longer dropped when its matching passage sits deep in the text.**
  The relevance floor judged such a hit by its opening when the semantic leg also returned it, unless the block leg happened to keep its nearest passage; it now always reads the hit's nearest block or chunk.
  ([#3646](https://github.com/The-Verscienta/kiln_cms/issues/3646) · [long form](docs/changelog/v1.15.1.md#search-floor-nearest-chunk))

- **A collaborative-editing room closes when its document is trashed, deleted permanently or restored, so rich text typed after a trash no longer reaches the restored draft.**
  The room drops its saved state and its editors' connections to it, and a room opened after the restore starts from the restored document. Only matters with the collaborative-editing prototype on.
  ([#3736](https://github.com/The-Verscienta/kiln_cms/pull/3736) · [long form](docs/changelog/v1.15.1.md#collab-room-trash-restore))

- **A comped membership's `activated_at` is now the time it was comped, in the console and in `membership.activated`.**
  It was set only by a payment, so a member who was only ever comped sent `activated_at: null`. A comp over a member who was ever active or comped keeps the first date. No migration; existing comped rows stay null.
  ([#3739](https://github.com/The-Verscienta/kiln_cms/pull/3739) · [long form](docs/changelog/v1.15.1.md#comp-stamps-activated-at))

- **A release preview now inlines a fragment as the release leaves its target: the target's release version when the same release publishes it, nothing when it takes it down.**
  It showed the target as published now, so a first publish previewed as nothing and a changed one as its old body; v1.15.0 shipped this as a known issue. Targets outside the release still resolve as published now.
  ([#3289](https://github.com/The-Verscienta/kiln_cms/issues/3289) · [long form](docs/changelog/v1.15.1.md#release-preview-fragment-overlay))

- **Backups: the Edit form of an S3 destination whose endpoint names a bucket says so and links to how to move it.**
  The table of stores that address a bucket in front of their host now follows each provider's docs: R2's `us` jurisdiction is added, and AWS China forms AWS doesn't offer are dropped.
  ([#3724](https://github.com/The-Verscienta/kiln_cms/pull/3724) · [long form](docs/changelog/v1.15.1.md#backup-s3-bucket-in-endpoint-hint))

- **An uploaded animated GIF or WebP keeps its animation.**
  Stripping its metadata on upload wrote every frame as one tall still image. Frame count, frame delays and loop count now survive, and EXIF, XMP and IPTC are still removed. Files already uploaded stay as they are; upload them again to get the animation back.
  ([#3729](https://github.com/The-Verscienta/kiln_cms/pull/3729) · [long form](docs/changelog/v1.15.1.md#animated-upload-keeps-frames))

- **Newsletter emails link video, audio, file and other site paths absolutely, and block titles nest under the heading before them.**
  Gallery, accordion, FAQ, how-to and sign-up titles were always `<h2>`; a media block with nothing picked no longer leaves an empty box. v1.15.0 shipped with the newsletter links as a known issue.
  ([#3744](https://github.com/The-Verscienta/kiln_cms/pull/3744) · [long form](docs/changelog/v1.15.1.md#block-render-gaps))

- **In a collaborative-editing room, only the tab that saves the room sends other people's rich text to the server, and that relay no longer keeps a session awake.**
  Every open tab used to push the whole body on each remote keystroke, so a viewer who wasn't typing never timed out and one letter became a save check per tab.
  ([#3462](https://github.com/The-Verscienta/kiln_cms/issues/3462) · [long form](docs/changelog/v1.15.1.md#collab-remote-edits-relay))

- **A target that changes again while a referrer's re-fire is running now re-fires that referrer once more. Before, the change was absorbed by the running re-fire, which had already read the old target, and the referrer kept the old expansion until the next change.**
  The queued re-fire waits for the running one, so two re-fires of one document never run side by side, and the wave stays bounded. v1.15.0 shipped this as a known issue. No migration, no API change.
  ([#3674](https://github.com/The-Verscienta/kiln_cms/issues/3674) · [#3675](https://github.com/The-Verscienta/kiln_cms/issues/3675) · [long form](docs/changelog/v1.15.1.md#refire-change-while-running))

- **A page or post opened at its path alias now shows its reference byline and inherited (`:fallback`) fields, as it does at its slug.**
  The alias route built its own page data and skipped both, so they rendered blank there. v1.15.0 shipped this as a known issue. No migration.
  ([#3193](https://github.com/The-Verscienta/kiln_cms/issues/3193) · [long form](docs/changelog/v1.15.1.md#alias-page-bylines-fallback))

- **Reference filters now also match a reference id stored in upper case, and GraphQL `ReferenceValue.ids`, the console's field columns, version diffs, bylines and the re-fire graph read a stored id in any case as the same record.**
  A seed, raw SQL or a restored backup could store `ABC…` where a save stores `abc…`. v1.15.0 shipped this as a known issue. Stored values are not rewritten; no migration.
  ([#3627](https://github.com/The-Verscienta/kiln_cms/issues/3627) · [long form](docs/changelog/v1.15.1.md#reference-id-any-case-remaining))

- **On a multi-node deployment, a read that refills a document's compiled artifact while it is re-fired no longer caches the old body.**
  The read could store the body it read before the re-fire, on its own node, for up to an hour. Resolves the [#3433](https://github.com/The-Verscienta/kiln_cms/issues/3433) known issue from 1.14.0 and 1.15.0. No migration.
  ([#3745](https://github.com/The-Verscienta/kiln_cms/pull/3745) · [long form](docs/changelog/v1.15.1.md#firing-cache-fill-guard))

- **Presentation console: reopening a block with an unsaved edit shows that
  edit, so the next keystroke extends it.**
  ([#3738](https://github.com/The-Verscienta/kiln_cms/issues/3738) · [long form](docs/changelog/v1.15.1.md#presentation-console-reopening-a-block-with-an-unsaved-edit-shows-that-edit-so))

- **The posture endpoint's `breached_passwords.facts.sign_in_check` is false under the Off policy.**
  It read `true` whenever the sign-in box was ticked, but under Off nothing is looked up at sign-in; the fact now says what happens, as it already did with `BREACHED_PASSWORD_CHECK=false`.
  ([#3737](https://github.com/The-Verscienta/kiln_cms/pull/3737) · [long form](docs/changelog/v1.15.1.md#posture-sign-in-check-off))

- **A new site slug or custom domain re-fires the site's published documents, so
  their bylines link to the new host.**
  ([#3751](https://github.com/The-Verscienta/kiln_cms/issues/3751) · [long form](docs/changelog/v1.15.1.md#a-new-site-slug-or-custom-domain-re-fires-the-sites-published-documents-so))

- **Federation: a document published, unpublished and published again now goes out under new `Create` and `Delete` activity ids, so servers that deduplicate on the id no longer drop it.**
  Both ids end with the publish's time; the object id is unchanged, so Mastodon still refuses the re-publish (#3712).
  ([#3734](https://github.com/The-Verscienta/kiln_cms/pull/3734) · [long form](docs/changelog/v1.15.1.md#federation-republish-ids))

- **The security-page publisher writes notices to a `security_notice` type that
  has no `affected` field, instead of stopping.**
  ([#3733](https://github.com/The-Verscienta/kiln_cms/issues/3733) · [long form](docs/changelog/v1.15.1.md#the-security-page-publisher-writes-notices-to-a-securitynotice-type-that-has-no))

- **A site with its own object storage shows its logo and brand images on form answer pages and newsletter pages.**
  A form's on-site thank-you, not-found and re-rendered pages and the `/newsletter` sign-up and unsubscribe pages left the site's bucket out of `img-src` and `media-src`, so the browser blocked images stored there.
  ([#3735](https://github.com/The-Verscienta/kiln_cms/pull/3735) · [long form](docs/changelog/v1.15.1.md#public-form-site-storage-csp))

### Security

- **Phoenix moves to 1.8.18 for EEF-CVE-2026-121807 (GHSA-mp48-9ff3-7rrv, high): decoding a socket message could use excessive memory.**
  `plug` moves to 1.20.5 with it. No config or API change.
  ([#3759](https://github.com/The-Verscienta/kiln_cms/pull/3759) · [long form](docs/changelog/v1.15.1.md#phoenix-1-8-18))
- **Image processing blocks libvips' untrusted loaders (SVG, CSV, raw, libvips' own format and, in other libvips builds, ImageMagick and the rest) for the whole VM at boot; Kiln accepts none of those formats.**
  `image` 1.0 found that its own attempt to block them never took effect. A boot on libvips older than 8.13, which cannot block them, now fails. Static analysis moves to `sobelow` 0.19, with every new finding reviewed.
  ([#3728](https://github.com/The-Verscienta/kiln_cms/pull/3728) · [long form](docs/changelog/v1.15.1.md#libvips-untrusted-loaders))

## [1.15.0] - 2026-12-09

Long form: [docs/changelog/v1.15.0.md](docs/changelog/v1.15.0.md) —
the 1.15.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.15.md](docs/whats-new/v1.15.md).

### Upgrade notes

- **If you publish security notices to kilncms.dev, add a custom field named `affected`, type JSON, to the `security_notice` content type before the next publish run.**
  The publish script (`scripts/publish/security.exs`) now writes a structured per-package range field and `System.halt(1)`s the whole run — policy page and every notice — until the field exists. Downstream sites that only read the notices feed need do nothing.
  ([#3573](https://github.com/The-Verscienta/kiln_cms/pull/3573) · [long form](docs/changelog/v1.15.0.md#security-notice-affected-field))
- **Newsletter: right after upgrading, let campaigns already queued go out (drain the `:newsletter` queue) before you delete a newsletter segment or a membership tier.**
  Campaigns queued before the upgrade don't record their segment's name, so one whose segment is deleted before it goes out still reaches every confirmed subscriber. The migration adds two nullable columns and is safe to roll back.
  ([#3593](https://github.com/The-Verscienta/kiln_cms/pull/3593) · [long form](docs/changelog/v1.15.0.md#newsletter-segment-delete-after-upgrade))
- **Never serve a database whose accounts `restore.sh` held from v1.14.1 or earlier; to roll back to an older release around a restore, restore with `RESTORE_KEEP_ACCOUNTS=1` and review the accounts by hand.**
  An older release refuses a held account's password and passkeys but still accepts its magic links, reset links and single sign-on, and has no page to approve it.
  ([#3600](https://github.com/The-Verscienta/kiln_cms/pull/3600) · [long form](docs/changelog/v1.15.0.md#held-database-needs-this-release))

- **Backups: an S3 destination whose endpoint names a bucket (`https://kiln.s3.amazonaws.com`) is now checked for overlap as each place it may write, so it and a destination it shares that bucket with may stop pruning until you delete one.**
  Backups, restores and edits keep working, and nothing is re-sent. No migration; rolling back is safe.
  ([#3618](https://github.com/The-Verscienta/kiln_cms/pull/3618) · [long form](docs/changelog/v1.15.0.md#backup-s3-bucket-in-endpoint-upgrade))

- **If a site with live blogs has records whose custom fields were written without a save (raw SQL, a restored backup, a 1.5.0 to 1.12.1 backfill run not repeated), run `mix kiln.links.backfill` once after upgrading.**
  Live blog updates now come from the reference edges, so an update with no edge drops out until its next save. No migration; rolling back is safe.
  ([#3631](https://github.com/The-Verscienta/kiln_cms/pull/3631) · [long form](docs/changelog/v1.15.0.md#live-blog-reads-reference-edges-upgrade))
- **Provenance: once you list a key id in `KILN_PROVENANCE_REVOKED_KEY_IDS`, keep it listed (removing it, or rolling back past this release, trusts the key again), and if you revoke the active key, mount its replacement in the same deploy.**
  Without a replacement nothing is signed and `/api/provenance/public-key` answers `503`. Carry the variable into restores and disaster recovery. No migration.
  ([#3711](https://github.com/The-Verscienta/kiln_cms/pull/3711) · [long form](docs/changelog/v1.15.0.md#provenance-revocation-upgrade))

### Breaking

- **Trashing content takes no content attributes: `deletePage(id:)` / `deleteEntry(id:)` need no `input`, and a delete that still sends `title`, `slug` or another attribute is refused and trashes nothing.**
  Before, the GraphQL input required `title` and `slug` (and `typeDefinitionId`), and the values sent were written onto the trashed row past every check an update runs. Drop the `input` (keep `expectedLockVersion` if you send it).
  ([#3717](https://github.com/The-Verscienta/kiln_cms/pull/3717) · [long form](docs/changelog/v1.15.0.md#delete-takes-no-attributes))
- **`scripts/restore.sh db` and `end-access` refuse to run without `RESTORE_KEEP_ADMIN=<an admin's email>` (every other staff account is held) or `RESTORE_KEEP_ACCOUNTS=1` (none is), and the success line `KILN_RESTORE_ACCESS_STATUS=ended-and-checked` is retired.**
  Success is now exactly `…=ended-held-and-checked` or `…=ended-and-checked-accounts-kept`; new exit 5 means nothing was held. `RESTORE_KEEP_ADMIN` needs psql 15 or later. Update restore scripts and automation.
  ([#3600](https://github.com/The-Verscienta/kiln_cms/pull/3600) · [long form](docs/changelog/v1.15.0.md#restore-keep-admin-required))

### Known issues

- **In the Presentation console, an unsaved edit to a block is lost when you open another block and come back.** Affects anyone editing in the Presentation console; the next keystroke writes the saved text back over the edit. Save each block before opening the next one.
  ([#3376](https://github.com/The-Verscienta/kiln_cms/issues/3376))

- **Unsaved edits in a related-record card are lost when you trash the page or use Publish changes or the Publish confirm.** Affects reference fields with "Let editors edit the related record here"; only Save and workflow steps save the cards first. Save the cards (or press Save) before trashing or publishing.
  ([#3256](https://github.com/The-Verscienta/kiln_cms/issues/3256))

- **Video, audio and file blocks in a newsletter email link nowhere.** Affects every newsletter campaign with such blocks: the email carries relative `/media/...` links. Until it is fixed, link the file's full URL in a text block instead.
  ([#3290](https://github.com/The-Verscienta/kiln_cms/issues/3290))

- **Restoring a version saved before a custom field was renamed leaves that field empty.** Affects version restore and release rollback after a field rename; the old key is dropped with a log warning. Copy the value from the version compare before restoring and re-enter it afterwards.
  ([#3371](https://github.com/The-Verscienta/kiln_cms/issues/3371))

- **A site whose custom domain was saved with capital letters is unreachable on that domain.** Affects site admins on multi-site installs; requests fall back to the default site, or are refused under strict host matching, with no error at save. Enter the custom domain in lower case.
  ([#3281](https://github.com/The-Verscienta/kiln_cms/issues/3281))

- **After a site's slug or custom domain changes, published pages keep linking to the old host.** Affects bylines and other absolute URLs in fired artifacts until each document is published again. Run `mix kiln.refire_all` after the change.
  ([#3282](https://github.com/The-Verscienta/kiln_cms/issues/3282))

- **A page opened at its path alias shows no reference byline and leaves inherited (`:fallback`) fields blank, though the same page at its slug shows both; link to the slug where that matters.**
  ([#3193](https://github.com/The-Verscienta/kiln_cms/issues/3193) · [long form](docs/changelog/v1.13.0.md#alias-page-bylines-fallback))

- **A release preview shows a fragment's currently published body, not the version the same release will publish; open the target's own entry in the preview to review it.**
  ([#3289](https://github.com/The-Verscienta/kiln_cms/issues/3289) · [long form](docs/changelog/v1.13.0.md#release-preview-fragments))

- **With many Hex plugins and a hex.pm that stays slow, the same plugins at the end of the list read Unknown on every plugin check; check those on hex.pm by hand.**
  ([#3165](https://github.com/The-Verscienta/kiln_cms/issues/3165) · [long form](docs/changelog/v1.13.0.md#plugin-health-tail-packages-unknown))

- **After `mix kiln.import.content`, body images still load from the old site.** Affects envelope imports with a media manifest: those images are never copied, and media usage doesn't track them. Keep the old site's media online, or re-upload and re-insert those images.
  ([#3326](https://github.com/The-Verscienta/kiln_cms/issues/3326))

- **On a site with its own storage bucket, its logo and images don't show on form thank-you and error pages or on `/newsletter`.** Affects sites with a site storage profile: those pages' policy doesn't allow the bucket. No workaround short of serving those images from the instance's storage.
  ([#3266](https://github.com/The-Verscienta/kiln_cms/issues/3266))

- **After a form entry is stored, a database failure or a very slow read can still show the visitor an error page or a timeout.** Affects embedded forms and forms with a redirect; the entry is kept, so a visitor who sends the form again creates a duplicate. Check Entries for duplicates after a database incident.
  ([#3550](https://github.com/The-Verscienta/kiln_cms/issues/3550))

- **On a multi-node deployment, a document's API artifact, sync, feeds and newsletters can show its previous body for up to an hour after an edit.** Only nodes that served the document before the edit are affected; unpublished documents are never served. Run `mix kiln.refire_all` or restart the nodes if it matters sooner.
  Fixed in [Unreleased]. ([#3433](https://github.com/The-Verscienta/kiln_cms/issues/3433))

- **In a collaborative-editing room, a viewer who isn't typing never times out for being idle, and every open tab saves the rich text on each remote edit.** Affects collaborative editing with several tabs open on one document; suspected from the code, not yet confirmed in a browser. Close tabs you aren't using.
  ([#3462](https://github.com/The-Verscienta/kiln_cms/issues/3462))

- **Rich text typed in a collaborative room after the page was trashed can be written into the draft when it is restored.** Affects pages edited by several people at once; reload the editor after a trash or restore before typing again.
  ([#3581](https://github.com/The-Verscienta/kiln_cms/issues/3581))

- **Some S3-compatible endpoint forms (Scaleway, OVHcloud, S3 Transfer Acceleration, China regions, R2 jurisdictions) are recognized from provider docs only.** Affects backup destinations on those providers; run **Test connection** after saving one, and enter the bucket separately if it fails.
  ([#3619](https://github.com/The-Verscienta/kiln_cms/issues/3619))

- **A reference id stored in upper or mixed case (a seed, raw SQL, an old backup) can miss in reference filters and some API answers.** Affects sites with ids written outside Kiln; lowercase the stored ids.
  ([#3627](https://github.com/The-Verscienta/kiln_cms/issues/3627))

- **Importing HTML drops the text beside an image when both sit inside the same link.** Affects WordPress, Ghost, envelope and portability imports; check imported pages with linked images and add the caption back.
  Fixed in [Unreleased]. ([#3644](https://github.com/The-Verscienta/kiln_cms/issues/3644))

- **With semantic search on, a long document matched by any search term can be dropped when its matching passage sits deep in the text.** Affects `KILN_ML=1` builds only; search with all the terms, or use keyword search.
  ([#3646](https://github.com/The-Verscienta/kiln_cms/issues/3646))

- **A 400 GraphQL answer with no error object is `:graphql` in the Elixir client and `KilnValidationError` in the JS client.** Affects code that handles both clients alike; check the HTTP status as well as the error class.
  ([#3649](https://github.com/The-Verscienta/kiln_cms/issues/3649))

- **A target that changes again while a page that references it is being re-rendered can leave that page on the older version.** Affects pages with reference fields or fragments; save the target once more, or run `mix kiln.refire_all`.
  ([#3675](https://github.com/The-Verscienta/kiln_cms/issues/3675))

- **A document published, unpublished and published again may not reach federated followers.** Affects sites with federation on; Mastodon in particular refuses a re-`Create` of a deleted post. Publish it under a new slug if it must reach them.
  ([#3677](https://github.com/The-Verscienta/kiln_cms/issues/3677))

- **A map or list stored in a number, date, select or plugin-typed custom field (written over the API) may still crash the content editor.** Affects records written by API clients with the wrong shape; correct the value over the API.
  ([#3687](https://github.com/The-Verscienta/kiln_cms/issues/3687))

- **The posture endpoint reports `breached_passwords.facts.sign_in_check: true` when the site policy is Off and nothing is checked at sign-in.** Affects consumers of the posture JSON; read the check's status (*fail* under Off) instead.
  ([#3692](https://github.com/The-Verscienta/kiln_cms/issues/3692))

- **After `SECRET_KEY_BASE` is changed and the old value lost, the generated provenance key stops signing with nothing logged, and the console's Generate button can't fix it.** Affects instances without a mounted key; mount one with `KILN_PROVENANCE_KEY_FILE`.
  ([#3699](https://github.com/The-Verscienta/kiln_cms/issues/3699))

- **A membership that was only ever comped sends `membership.activated` with `activated_at: null`.** Affects webhook receivers; use the event's `occurred_at` as the start of access for comps.
  ([#3704](https://github.com/The-Verscienta/kiln_cms/issues/3704))

### Added

- **Redirects can be managed over the API: `POST` and `DELETE /api/json/redirects`, `GET /api/json/redirects/:id`, and GraphQL `redirects`, `redirect`, `createRedirect` and `destroyRedirect`.**
  Creating needs a `:read_write` key or a JWT on an admin account; deleting is a hard delete, so it takes an admin's JWT and no key. Every writer, the editor and the importer included, now refuses a path with a query string, the site root, a target that isn't a record of that type on the site, or a redirect at the target's own address. No migration.
  ([#3671](https://github.com/The-Verscienta/kiln_cms/pull/3671) · [long form](docs/changelog/v1.15.0.md#redirect-api))
- **Provenance: revoke a signing key you no longer trust by listing its id in `KILN_PROVENANCE_REVOKED_KEY_IDS` (or `:revoked_key_ids`); it then verifies nothing, signs nothing and is never published, whether retired, mounted or the key `/setup` generated.**
  Additive: a `reason` on the verify status, a `revoked` id list on the public key, and a revoked state on the console overview. A revoked active key answers `503` with `Retry-After`; a malformed id refuses to boot.
  ([#3711](https://github.com/The-Verscienta/kiln_cms/pull/3711) · [long form](docs/changelog/v1.15.0.md#provenance-key-revocation))

### Changed

- **The security log now records which second factor a sign-in passed, or which one a refusal came through — TOTP, passkey or recovery code — as a `second_factor` metadata key and a sub-line on the page.**
  No migration, no CSV or API change; a refused recovery code reads as `totp`, since the code form can't tell it from a wrong authenticator code.
  ([#3567](https://github.com/The-Verscienta/kiln_cms/pull/3567) · [long form](docs/changelog/v1.15.0.md#second-factor-sign-in-log))
- **Headless sign-in error `detail` strings now go through gettext, with Spanish and French, for a caller that opts into a locale with an `/es` or `/fr` path prefix.**
  The machine `code` values are unchanged and the default English response is byte-identical; alert emails stay English.
  ([#3567](https://github.com/The-Verscienta/kiln_cms/pull/3567) · [long form](docs/changelog/v1.15.0.md#headless-sign-in-error-locale))
- **Docs: after a restore because of a break-in, or after removing someone's access, keep the site closed for 24 hours if any node ran v1.13.x or earlier.**
  Collaborative-editing tokens those releases created aren't tied to a session and are accepted for up to 24 hours (#2490); ending sessions or changing `TOKEN_SIGNING_SECRET` doesn't stop them. A routine restore needs no wait.
  ([#3569](https://github.com/The-Verscienta/kiln_cms/pull/3569) · [long form](docs/changelog/v1.15.0.md#restore-reopen-wait))
- **Docs: the secrets-rotation runbook now lists everything `SECRET_KEY_BASE` keys, including sync and change-feed cursors, sign-in unlock links, emailed enrollment codes, signed image-transform URLs and the generated provenance key, with what each does on rotation.**
  "If the old value leaked" now names a rotation for every encrypted column. Set `KILN_IMAGE_TRANSFORM_KEY` to keep signed image URLs working across a rotation. Docs only.
  ([#3697](https://github.com/The-Verscienta/kiln_cms/pull/3697) · [long form](docs/changelog/v1.15.0.md#secret-key-base-blast-radius))
- **The security log now records a `socket_session_ended` event ("Signed-out socket closed") when the periodic re-check closes a `/ws/gql` subscription socket because its bearer sign-in ended — revoked, deleted or expired.**
  Sampled and jti-less: target type `session`, no target id, `surface: "gql"`. The "session activity could not be read" warning is now capped to one line per node per database outage. No migration.
  ([#3572](https://github.com/The-Verscienta/kiln_cms/pull/3572) · [long form](docs/changelog/v1.15.0.md#socket-session-ended-event))
- **Form builder: a condition that tests a dropdown, radio or checkbox-group option you've since removed or retyped is now flagged, on the preview, in its Conditional logic and after the options save; the save itself is never refused and the stored rule is unchanged.**
  The "Condition names a removed field" badge now reads "Condition can't apply: the field is always shown", and the Conditional logic section warns that condition values are public. No migration, no API change.
  ([#3584](https://github.com/The-Verscienta/kiln_cms/pull/3584) · [long form](docs/changelog/v1.15.0.md#form-condition-gone-option))
- **Form Entries tab: on a form that sends mail, a note now says that marking an entry spam, or deleting it, before its notification or confirmation email is sent cancels that email.**
  The behavior is unchanged since #2992; "Mark as reviewed" cancels nothing.
  ([#3584](https://github.com/The-Verscienta/kiln_cms/pull/3584) · [long form](docs/changelog/v1.15.0.md#form-entries-mail-hint))

- **Open editors now learn at once when their document is trashed, deleted permanently or restored, from any surface, instead of on their next write; a restore turns a "moved to the trash" editor into a Reload offer, with saving paused until Reload.**
  The content editor's Settings tab also gains a **Restore from Trash** link to `/editor/trash` for admins. No migration, config or API change.
  ([#3580](https://github.com/The-Verscienta/kiln_cms/pull/3580) · [long form](docs/changelog/v1.15.0.md#editors-learn-of-trash-at-once))
- **An open inline reference card now learns at once when its record is trashed, deleted permanently or restored elsewhere, instead of on its next save; a restored editor's disabled Save now says "Reload to keep editing; saving is paused after a restore."**
  No migration, config or API change.
  ([#3592](https://github.com/The-Verscienta/kiln_cms/pull/3592) · [long form](docs/changelog/v1.15.0.md#inline-card-lifecycle))
- **Newsletter: the subscriber list now shows the newest 50 with a Load more button, instead of a fixed newest 100, and a Search subscribers by email box finds any part of an address, ignoring case, across the whole list.**
  Admin-only, through a new `:admin_list` read (`Newsletter.search_subscribers/2`); no migration, config or API change.
  ([#3585](https://github.com/The-Verscienta/kiln_cms/pull/3585) · [long form](docs/changelog/v1.15.0.md#newsletter-subscriber-search))
- **Federation: under Recent deliveries, `/editor/federation` now says a row is per inbox, so a server that shares an inbox shows one delivery for all its followers there.**
  Text only, in English, Spanish and French; no migration, config or API change.
  ([#3693](https://github.com/The-Verscienta/kiln_cms/pull/3693) · [long form](docs/changelog/v1.15.0.md#federation-deliveries-per-inbox-note))
- **Password policy: the "Also check administrators' passwords when they sign in" box now links to its guide, and the Security posture's Breached passwords line adds "Administrators are also checked at sign-in." when the box is on under Block or Warn.**
  The check's status and `facts` are unchanged; only the free-text `summary` gains a sentence. No migration, config or API change.
  ([#3691](https://github.com/The-Verscienta/kiln_cms/pull/3691) · [long form](docs/changelog/v1.15.0.md#password-policy-sign-in-guide-link))
- **The provenance endpoints' `503` now carries the fixed detail "Signing key unavailable."; the cause is in the server log.**
  Same status and `code` (`provenance_unavailable`); the log line is written once per cause on each node. No migration.
  ([#3711](https://github.com/The-Verscienta/kiln_cms/pull/3711) · [long form](docs/changelog/v1.15.0.md#provenance-unavailable-fixed-detail))

### Fixed

- **A map or list in a number, date, select, people or plugin-typed custom field no longer crashes the content editor.**
  The field opens or reads as empty instead, whether the value was posted to the editor or already stored (raw SQL, an old backup, a field changed from JSON).
  ([#3720](https://github.com/The-Verscienta/kiln_cms/pull/3720) · [long form](docs/changelog/v1.15.0.md#editor-typed-field-shape))
- **Saving an account's site audiences on the Accounts page changes only the boxes you changed.**
  It wrote the whole set the page showed, so a stale page undid what another admin, a billing recompute or an approval wrote since it loaded; a page from before the upgrade is refused as out of date.
  ([#3716](https://github.com/The-Verscienta/kiln_cms/pull/3716) · [long form](docs/changelog/v1.15.0.md#audiences-save-keeps-later-changes))
- **A newsletter campaign's Sent, Failed and Skipped add up to its total even when its fan-out was retried.**
  A retry re-stamped the total from a fresh subscriber read while keeping the first run's mail jobs, so someone who unsubscribed in between was skipped but left out of the total. The total is now counted from the campaign's mail jobs once the fan-out is done.
  ([#3715](https://github.com/The-Verscienta/kiln_cms/pull/3715))
- **Bulk-adding to a full release says the release is full and how many records it refused.**
  The console reported them as generic skips, so a full release looked like records already in another release; the run now also stops trying once the release is full.
  ([#3706](https://github.com/The-Verscienta/kiln_cms/pull/3706) · [long form](docs/changelog/v1.15.0.md#bulk-add-release-full))
- **`scripts/restore.sh` creates the database, and the drill's teardown hint drops it, on the server `RESTORE_DATABASE_URL` names.**
  Both used libpq's default server before, so a restore to another host left a stray empty database locally and the printed `dropdb` pointed there. The drill's throwaway-name check now ignores case.
  ([#3705](https://github.com/The-Verscienta/kiln_cms/pull/3705) · [long form](docs/changelog/v1.15.0.md#restore-target-server))
- **Comping a member who is already comped no longer re-sends `membership.activated`, and `canceled_at` is the latest cancellation.**
  A comp now records the status the membership really had (`previous_status: "canceled"` for a canceled member), and a member who lapses twice reports the second date.
  ([#3702](https://github.com/The-Verscienta/kiln_cms/pull/3702) · [long form](docs/changelog/v1.15.0.md#membership-comp-transitions))
- **The content editor no longer crashes when a change puts a map or list into a text field.**
  That covers the page title, a block's or a nested column block's text, and a text custom field; the value now counts as empty.
  ([#3688](https://github.com/The-Verscienta/kiln_cms/pull/3688) · [long form](docs/changelog/v1.15.0.md#editor-non-string-values))
- **Media uploads answer a timeout or a transient storage error with an error a client can act on.**
  `POST /api/media/import-url` stops a download after 60 seconds (`422 fetch_failed`), and completing a direct upload answers `503 storage_unavailable` (retry the same token) instead of `not_uploaded` when the object store can't be reached.
  ([#3696](https://github.com/The-Verscienta/kiln_cms/pull/3696) · [long form](docs/changelog/v1.15.0.md#media-upload-timeouts))
- **A newsletter campaign now counts the recipients it skipped, and a hung last delivery attempt is always counted as failed.**
  Subscribers who unsubscribed, were erased or hard-bounced between fan-out and delivery show in a new **Skipped** column instead of in no count. Campaigns sent before the upgrade show 0 skipped.
  ([#3689](https://github.com/The-Verscienta/kiln_cms/pull/3689) · [long form](docs/changelog/v1.15.0.md#newsletter-skipped-count))
- **Job logs and Sentry error reports no longer contain mail recipients' addresses.**
  The job log names the worker, queue, id, attempt, state and a scrubbed error instead of the job's arguments, and logs failures at warning.
  ([#3686](https://github.com/The-Verscienta/kiln_cms/pull/3686) · [long form](docs/changelog/v1.15.0.md#job-log-no-args))
- **A page or site setting read while a save was committing is no longer cached with the old value.**
  It could stay stale until its cache expired: up to an hour for published content, 5 minutes for most settings, 60 seconds for the admin allowlist and sign-in policies. No configuration change.
  ([#3684](https://github.com/The-Verscienta/kiln_cms/pull/3684) · [long form](docs/changelog/v1.15.0.md#content-cache-fill-guard))
- **A large audio or video upload on a slow uplink is now promoted out of quarantine instead of timing out on every attempt.**
  Its metadata-strip job gets time in proportion to the file's size, from 10 minutes up to 2 hours, and the quarantine sweep leaves a running strip alone for that long plus 15 minutes. No configuration change.
  ([#3680](https://github.com/The-Verscienta/kiln_cms/pull/3680) · [long form](docs/changelog/v1.15.0.md#av-strip-timeout))
- **Each edit of a federated document now goes out as its own `Update`, so servers that drop repeated activity ids no longer ignore every edit after the first.**
  A retry of the same edit keeps its id. No configuration change.
  ([#3679](https://github.com/The-Verscienta/kiln_cms/pull/3679) · [long form](docs/changelog/v1.15.0.md#federation-update-ids))
- **Stripping metadata from an uploaded audio or video file no longer leaves a `kiln-avstrip-*` copy in the temp directory when ffmpeg times out or raises.**
  The removal after a timeout now waits for ffmpeg to be killed, so a last write can't recreate the file.
  ([#3678](https://github.com/The-Verscienta/kiln_cms/pull/3678) · [long form](docs/changelog/v1.15.0.md#strip-temp-cleanup))
- **A publish, edit, tag rename, pasted embed URL or locale-chain change made while its background job was running is no longer dropped as a duplicate.**
  Artifacts, search indexes, embeddings, shared fields and oEmbed cards no longer stay stale until the next change. Jobs for the same document now run one after another.
  ([#3676](https://github.com/The-Verscienta/kiln_cms/pull/3676) · [long form](docs/changelog/v1.15.0.md#jobs-one-at-a-time))
- **The governance dashboard's content health list shows the most overdue records first, even when a content type has more than 500 records needing attention.**
  It read 500 per type in no particular order, so the worst ones could be left out.
  ([#3670](https://github.com/The-Verscienta/kiln_cms/pull/3670) · [long form](docs/changelog/v1.15.0.md#health-summary-worst-first))
- **Editing, uploading or deleting a media item no longer risks a page being cached with the old media for up to an hour.**
  The delivery cache is cleared after the change is saved, not just before.
  ([#3669](https://github.com/The-Verscienta/kiln_cms/pull/3669) · [long form](docs/changelog/v1.15.0.md#media-bust-after-commit))
- **On a multi-node deployment, re-firing or unpublishing a document now evicts its compiled artifact on every node, not only the one that did the work.**
  The other nodes served the old body for up to an hour. They now drop it and refill from the database.
  ([#3669](https://github.com/The-Verscienta/kiln_cms/pull/3669) · [long form](docs/changelog/v1.15.0.md#firing-cache-cluster-evict))
- **On a multi-node deployment, unpublishing, trashing or gating a live page now clears its cached HTML, sitemaps, `llms.txt` and feeds on every node, not only the one that took the write.**
  The other nodes served the old anonymous page, a page just made member-only included, for up to an hour. Rolling deploys need no steps.
  ([#3709](https://github.com/The-Verscienta/kiln_cms/pull/3709) · [long form](docs/changelog/v1.15.0.md#content-cache-cluster-bust))
- **Account and invitation mail checks the suppression lists again when it is sent, so an address that hard-bounces while its mail waits or retries is not mailed.**
  A skipped job completes without being listed as a delivery failure. No kind of mail is exempt, as at enqueue.
  ([#3667](https://github.com/The-Verscienta/kiln_cms/pull/3667) · [long form](docs/changelog/v1.15.0.md#delivery-worker-send-time-suppression))
- **`GET /api/sync` no longer answers `503 artifact_compiling` for a whole page while one document on it is compiling: it serves the rest, names the document in a new `pending` list, and the cursor carries it until it has fired.**
  A document with a queued fire but a stored artifact is served its last good artifact. Additive: a client that ignores `pending` still gets the document one request later; `503` remains for a page with more than 25 unfired documents.
  ([#3657](https://github.com/The-Verscienta/kiln_cms/pull/3657) · [long form](docs/changelog/v1.15.0.md#sync-pending-documents))
- **A video poster frame that fails or times out no longer leaves its `kiln-poster-*.jpg` file in the temp directory.**
  Only the "no frame" outcome removed it before, so failed posters piled up there. No configuration change.
  ([#3660](https://github.com/The-Verscienta/kiln_cms/pull/3660) · [long form](docs/changelog/v1.15.0.md#poster-temp-cleanup))
- **The hourly event-occurrence sweep no longer stops at 200 events it can't update, leaving every event behind them showing a past date.**
  Each event it can't update is still logged and retried on the next run. The warning "could not be advanced; leaving them for the next run" is gone.
  ([#3654](https://github.com/The-Verscienta/kiln_cms/pull/3654) · [long form](docs/changelog/v1.15.0.md#events-sweep-keyset))
- **The backup heartbeat no longer starts a second backup-directory id read beside one that is still running after an error, and no longer stops reading the id after an error that follows a finished read.**
  The error is logged and the beat still goes out with no id, as before. No configuration change.
  ([#3648](https://github.com/The-Verscienta/kiln_cms/pull/3648) · [long form](docs/changelog/v1.15.0.md#heartbeat-id-read-tracking))
- **WordPress and Ghost imports keep an image that isn't alone in its paragraph, as a link to the picture labeled with its alt text, instead of dropping it.**
  A standalone image is still an image block. Content imported before this release is not repaired.
  ([#3645](https://github.com/The-Verscienta/kiln_cms/pull/3645) · [long form](docs/changelog/v1.15.0.md#html-import-inline-images))
- **The content editor no longer crashes on a gallery, accordion, FAQ or how-to title that isn't text, or on rich-text lists and tables with malformed entries.**
  Only the editor who sent such a change was affected, and it could not be saved.
  ([#3645](https://github.com/The-Verscienta/kiln_cms/pull/3645) · [long form](docs/changelog/v1.15.0.md#editor-malformed-draft-values))
- **`mix kiln.links.backfill --reconcile` (or `bin/kiln_cms rpc 'KilnCMS.Release.reconcile_nested_reference_links()'` on a release) writes the reference links inside group rows and flexible items that the 1.12.1 backfill dropped and the plain backfill never restores.**
  Insert-only and safe beside saves; it never writes the records themselves. Run it once if live blogs or reverse fields miss updates referenced from inside a group or flexible field.
  ([#3640](https://github.com/The-Verscienta/kiln_cms/pull/3640) · [long form](docs/changelog/v1.15.0.md#links-backfill-reconcile-nested))
- **`GET /api/search` no longer answers `partial: true` because of a section that found nothing, when the query budget ran out before that section was reranked.**
  A section with no hits has nothing to rerank, so it is no longer listed under `incomplete`; a section with hits that misses its rerank still is. No change to the response shape.
  ([#3639](https://github.com/The-Verscienta/kiln_cms/pull/3639) · [long form](docs/changelog/v1.15.0.md#search-empty-section-not-partial))
- **Public forms: a field named `slug` now receives the visitor's answer, and a submission whose `locale` is too long or not a valid value is accepted with no language recorded instead of returning a 500.** Both `POST /forms/:slug` and `POST /api/forms/:slug` now read a submission from the request body only; values in the query string of a submission POST are no longer read.
  ([#3615](https://github.com/The-Verscienta/kiln_cms/pull/3615) · [long form](docs/changelog/v1.15.0.md#form-submission-body-params))
- **A site storage profile for an S3-compatible provider whose region AWS doesn't have (Backblaze B2 `us-west-004`, Wasabi `us-central-1`) now works.** Uploads to it were refused as unreadable settings, and saving such a region with no endpoint failed with an error instead of asking for the endpoint.
  ([#3614](https://github.com/The-Verscienta/kiln_cms/pull/3614) · [long form](docs/changelog/v1.15.0.md#site-storage-non-aws-region))
- **Scanner guard: an automatic IP-block rule is now told apart by its actor-set `source`, not the "Automatic:" note, so an admin rule merely noted "Automatic:" no longer counts toward the guard's rule cap or shows as automatic on `/editor/ip-blocks`.** The console marks scanner-guard rules with an **Automatic** badge and states their refusals are logged but raise no security alert, and `kiln_cms.ip_block.refused.count` is now tagged by the matched rule's `source`.
  ([#3570](https://github.com/The-Verscienta/kiln_cms/pull/3570) · [long form](docs/changelog/v1.15.0.md#scanner-guard-automatic-by-source))
- **A visual-editing bridge (`/ws/bridge`) connection opened with an API key now stops streaming drafts within one re-check interval when the key expires or is revoked by a path that broadcasts nothing; the re-check re-verifies the key by id each interval instead of trusting the connect-time record.**
  Revoking or rotating a key through its normal action still closes its sockets at once. Resolves the [#3521](https://github.com/The-Verscienta/kiln_cms/issues/3521) known issue from 1.14.0. No migration.
  ([#3572](https://github.com/The-Verscienta/kiln_cms/pull/3572) · [long form](docs/changelog/v1.15.0.md#bridge-socket-reverify-api-key))
- **Plugin health now matches a multi-package security notice against each plugin's own version range, via a new structured `affected` field, so an affected plugin reads as affected instead of "unknown" on System → Plugins.**
  Notices without the field (Hex advisories, entries published before it) keep the legacy joined-string behavior. No migration; the feed's `package`/`affected_versions` are unchanged, so readers are unaffected.
  ([#3573](https://github.com/The-Verscienta/kiln_cms/pull/3573) · [long form](docs/changelog/v1.15.0.md#plugin-health-per-package-match))
- **Automation rules and search synonym rows now show a labelled red Delete button instead of a faint trash icon, since each sits beside two text actions; deleting an automation rule now says its actions stop running.**
  The other console rows the audit covered keep their icon-only delete, which the design rule allows.
  ([#3576](https://github.com/The-Verscienta/kiln_cms/pull/3576) · [long form](docs/changelog/v1.15.0.md#console-row-delete-labels))
- **Form builder: after a field rename, the panel now says how many entries keep the old key, only when some do, and the line clears on the next save that changes something.**
  It used to say "Entries already received keep the old key" on any form with entries, and kept saying it. Counted by key name, so spam entries and those of a deleted field of the same name count too.
  ([#3584](https://github.com/The-Verscienta/kiln_cms/pull/3584) · [long form](docs/changelog/v1.15.0.md#form-rename-entries-count))
- **Form builder and form settings: error messages no longer end in "..", start with "Error returned from", or join several errors with "; ".**
  Both pages now use the consoles' shared formatter. The builder's preview also says a drag saves the order as you drop.
  ([#3584](https://github.com/The-Verscienta/kiln_cms/pull/3584) · [long form](docs/changelog/v1.15.0.md#form-console-error-messages))

- **The Team page's row summaries and the member form's "Currently inherited" hint now name content types by the labels the pickers use ("Page", "Custom content types (all of them)") instead of stored keys such as `entry`; a key the site has no type for reads "(not found)".**
  Display only; stored scopes are unchanged.
  ([#3578](https://github.com/The-Verscienta/kiln_cms/pull/3578) · [long form](docs/changelog/v1.15.0.md#team-scope-type-labels))

- **The content list's bulk Delete prompt now shows the configured trash retention (`config :kiln_cms, :trash, retention_days`) instead of always saying 30 days.**
  ([#3580](https://github.com/The-Verscienta/kiln_cms/pull/3580) · [long form](docs/changelog/v1.15.0.md#bulk-trash-prompt-retention))
- **Newsletter: the segment and subscriber delete buttons are named for screen readers ("Delete segment <name>", "Remove subscriber <address>"), and their confirms now say what happens: a segment's subscribers stay subscribed; a removed subscriber gets no more mail and must sign up and confirm again.**
  ([#3585](https://github.com/The-Verscienta/kiln_cms/pull/3585) · [long form](docs/changelog/v1.15.0.md#newsletter-delete-labels))
- **A malformed reference-field `selection` is now refused with a whole, translated sentence naming the key, such as "filters can't be empty", instead of "is not valid: it filters is empty" in English only.**
  The error text changed (it was never a contract); code that matched "is not valid: it" should match on the error's field instead.
  ([#3588](https://github.com/The-Verscienta/kiln_cms/pull/3588) · [long form](docs/changelog/v1.15.0.md#reference-selection-shape-messages))
- **The fields admin's "too many tags" warning under "Let editors narrow the search by" now follows what the picker offers: none when every target type names its tags, a new one when those named tags exceed 500, and a note when every target type pins a category.**
  ([#3588](https://github.com/The-Verscienta/kiln_cms/pull/3588) · [long form](docs/changelog/v1.15.0.md#selection-filter-warnings-follow-picker))
- **A saved view that lost a locale, content type, sort or consent kind is now marked and says so when opened, as a lost field already did, and Save view stays offered while it is current to keep what is left as a new view.**
  The original view is unchanged; a deleted category or tag is still not a loss. No migration, no API change.
  ([#3591](https://github.com/The-Verscienta/kiln_cms/pull/3591) · [long form](docs/changelog/v1.15.0.md#saved-view-losses))
- **Newsletter: a campaign queued to a segment that is deleted, by hand or with its membership tier, before the campaign goes out is now failed and mails nobody; before this fix it went to every confirmed subscriber, so admins may want to check their campaign history.**
  The history names such a campaign's segment "(deleted segment)" and says why it failed; a tier's segment shows "Follows its membership tier" instead of a delete button, and removing an unsubscribed row warns the address could be mailed again. No new status; two nullable columns, rollback-safe.
  ([#3593](https://github.com/The-Verscienta/kiln_cms/pull/3593) · [long form](docs/changelog/v1.15.0.md#newsletter-deleted-segment-fails-campaign))

- **Form builder: values typed on the General, Notifications, Confirmations and Embed tabs are kept until you save them. Before, closing a message could quietly put them back to their stored values, and the next Save stored the old values and still said "Saved."** Check settings saved that way.
  ([#3589](https://github.com/The-Verscienta/kiln_cms/pull/3589) · [long form](docs/changelog/v1.15.0.md#form-builder-settings-drafts))
- **Form builder: a settings tab with unsaved values is marked with a dot, leaving the page asks first, a field rename rewrites unsaved autoresponder text instead of discarding it, and Save refuses to write over a setting another admin changed meanwhile.**
  The refused tab keeps your typed values and says which settings moved; a second Save writes. No migration.
  ([#3594](https://github.com/The-Verscienta/kiln_cms/pull/3594) · [long form](docs/changelog/v1.15.0.md#form-builder-draft-cues))
- **Content editor: after a refused save, the Custom fields panel switches to the first tab holding an error, even when you had picked another tab, and its error marks say "Has errors" to screen readers and on hover.**
  The fields admin's Section hint now mentions tabs and fieldsets, not only collapsible headings. No migration, no API change.
  ([#3595](https://github.com/The-Verscienta/kiln_cms/pull/3595) · [long form](docs/changelog/v1.15.0.md#custom-fields-error-tab))
- **Console: with the sidebar collapsed to the rail, the Configure link's tooltip says which screens Essentials hides under it, and screen readers hear it as the link's description. Your settings' Email notifications section says task assignments and the daily task digest are always sent.**
  No migration, no API change.
  ([#3596](https://github.com/The-Verscienta/kiln_cms/pull/3596) · [long form](docs/changelog/v1.15.0.md#console-hints-rail-and-task-mail))
- **Content editor: an editor refused a content type now lands on the access-denied page, which names the type and who can add it to their content types, instead of a passing message on the dashboard.**
  No migration, no API change.
  ([#3597](https://github.com/The-Verscienta/kiln_cms/pull/3597) · [long form](docs/changelog/v1.15.0.md#access-denied-content-type))
- **System: when the plugin check didn't finish before the page stopped waiting and nothing was kept, System now says "The plugin check didn't finish in time. Reload to try again." instead of reporting that Hex or the notices feed could not be reached.**
  The Security posture check's wording is unchanged. No migration, no API change.
  ([#3598](https://github.com/The-Verscienta/kiln_cms/pull/3598) · [long form](docs/changelog/v1.15.0.md#plugin-check-timeout-line))
- **Backups: the note that turns downloads off now follows the organization count while the page is open, so a second organization hides the Download menus without a reload, and it says when Kiln can't tell yet how many organizations there are.**
  Downloads stay refused exactly as before; only the page's display and wording change. No migration, no API change.
  ([#3599](https://github.com/The-Verscienta/kiln_cms/pull/3599) · [long form](docs/changelog/v1.15.0.md#backup-download-note-follows-org-count))
- **The re-fire wave no longer grows without bound in a densely cross-referenced site: it stops at a document whose re-fired artifacts came out unchanged, pending `FireWorker` and `RefireWorker` jobs deduplicate however far behind the queue is, a wave goes at most four hops out, and re-fires run below editors' saves (`priority: 5`).**
  A batch edit in a catalogue of documents that reference each other grew the `:firing` queue to hundreds of thousands of jobs, held editors' saves for hours, and stalled `/api/sync` behind them. No migration, no API change; to clear a backlog already queued, see the long form.
  ([#3632](https://github.com/The-Verscienta/kiln_cms/pull/3632) · [long form](docs/changelog/v1.15.0.md#refire-wave-bounded))
- **Backups: a new S3 destination whose endpoint is a bucket's own address on a known store (AWS, R2, B2, Wasabi, Scaleway, OVHcloud, Linode, Spaces, GCS) is refused with the service endpoint to use, so two destinations on one bucket can no longer prune each other's backups.**
  Other hosts, such as a MinIO, are never refused; destinations stored before keep working.
  ([#3618](https://github.com/The-Verscienta/kiln_cms/pull/3618) · [long form](docs/changelog/v1.15.0.md#backup-s3-bucket-in-endpoint))

- **A reference id stored in upper or mixed case now names the same record everywhere a save, edge, reverse field, `on_target_delete: :clear`, GraphQL reference edit, delivery or live blog compares it, and only a 36-character text uuid counts as an id.**
  Saves no longer rebuild such an edge or trip `max_sources`, `[A, a]` no longer fails, and a readable target is no longer masked. Reference filters take the id in any case. No migration.
  ([#3631](https://github.com/The-Verscienta/kiln_cms/pull/3631) · [long form](docs/changelog/v1.15.0.md#reference-id-any-case))
- **Public forms, newsletter sign-up, registration and first-run setup answer a field error, not a server error, for a value with a null character (U+0000) or invalid UTF-8; a newsletter display name is cleaned instead.**
  Nothing is stored. Line breaks and tabs in form answers are kept. No migration.
  ([#3711](https://github.com/The-Verscienta/kiln_cms/pull/3711) · [long form](docs/changelog/v1.15.0.md#unstorable-text-field-error))
- **A plain `POST /auth/user/password/reset_request` now redirects to `/sign-in` with the reset form's message instead of a server error.**
  The answer is the same whether or not the address has an account. No migration.
  ([#3711](https://github.com/The-Verscienta/kiln_cms/pull/3711) · [long form](docs/changelog/v1.15.0.md#reset-request-post-redirect))

### Security

- **The provenance endpoints' `503` could include the `signing_key` configuration, so a key configured as a raw value was readable by anyone (GHSA-454q-p6gc-fmh7, medium).**
  Fixed by the fixed 503 detail under Changed. If a raw value was ever configured, mount a new key and revoke the old id.
  ([#3711](https://github.com/The-Verscienta/kiln_cms/pull/3711) · [long form](docs/changelog/v1.15.0.md#provenance-503-key-config))
- **A provenance signing key could not be revoked, so a key you no longer trusted kept verifying (GHSA-rp87-q5v3-86j9, low).**
  Fixed by `KILN_PROVENANCE_REVOKED_KEY_IDS` under Added.
  ([#3711](https://github.com/The-Verscienta/kiln_cms/pull/3711) · [long form](docs/changelog/v1.15.0.md#provenance-key-not-revocable))
- **Anonymous requests with a null character, or a direct password-reset `POST`, caused server errors (GHSA-425r-4wmf-638x, low).**
  Fixed by the two entries under Fixed.
  ([#3711](https://github.com/The-Verscienta/kiln_cms/pull/3711) · [long form](docs/changelog/v1.15.0.md#null-character-server-errors))
- **A runtime policy check in `ash` could decide on attributes it was not given, after a narrowed `select` or on an update or destroy; upgraded `ash` 3.38.1 → 3.39.1 to clear it (GHSA-85xv-49qm-66hh / CVE-2026-135701, high).** ([#3568](https://github.com/The-Verscienta/kiln_cms/pull/3568))
- **`forbid_if` and `authorize_unless` in `ash` could allow exactly the records a runtime check should forbid; cleared by the same 3.39.1 bump (GHSA-82c8-2w33-xggc / CVE-2026-126333, high).** ([#3568](https://github.com/The-Verscienta/kiln_cms/pull/3568))
- **Atomic bulk update and destroy in `ash` could skip the read policies of related records in the filter, disclosing them through which rows change; cleared by the same 3.39.1 bump (GHSA-hg4m-9gg5-r5hj / CVE-2026-137159, medium).** ([#3568](https://github.com/The-Verscienta/kiln_cms/pull/3568))
- **`ash_authentication` could store plaintext API keys in its audit-log entries; upgraded `ash_authentication` 5.0.0-rc.16 → 5.0.0-rc.19 to clear it (GHSA-m7jx-358r-4v58 / CVE-2026-139967, medium). The bump pulls `assent` 0.3.2 → 0.4.0, which wraps HTTP-adapter errors differently; the site-SSO adapter now unwraps that wrapper so a refused provider URL still reports its SSRF reason.** ([#3574](https://github.com/The-Verscienta/kiln_cms/pull/3574))
- **`yaml_elixir` allowed exponential alias expansion in `YamlElixir.Mapper`, so a crafted YAML document could exhaust memory; upgraded `yaml_elixir` 2.12.2 → 2.13.0 to clear it (GHSA-598v-rvxm-fcp8 / CVE-2026-140436, medium).** ([#3574](https://github.com/The-Verscienta/kiln_cms/pull/3574))
- **`ash_sql` read a tenant-scoped aggregate in the enclosing query's tenant, leaking rows across tenants; upgraded `ash_sql` 0.8.7 → 0.9.2 to clear it (GHSA-3496-vm79-25q9 / CVE-2026-128360, low).** ([#3574](https://github.com/The-Verscienta/kiln_cms/pull/3574))
- **`ash_graphql`'s relay `node(id:)` query ignored a resource's `depth_limit`, so one query could force an arbitrarily deep relationship traversal; upgraded `ash_graphql` 1.13.0 → 1.13.1 to clear it (GHSA-f6hw-6rgq-76gr / CVE-2026-125657, high).** Kiln's schema sets neither `relay_ids?` nor `depth_limit` (its GraphQL limits are Absinthe complexity and token caps), so the bypass was not reachable here. ([#3612](https://github.com/The-Verscienta/kiln_cms/pull/3612))
- **`ash` ran a generic action's transaction hooks before authorizing the actor, so a denied caller could still make them run; upgraded `ash` 3.39.1 → 3.39.2 to clear it (GHSA-q472-8jmg-pv57 / CVE-2026-137446, low).** No Kiln generic action adds a transaction hook. ([#3612](https://github.com/The-Verscienta/kiln_cms/pull/3612))
- **`ash_authentication` 5.0.0-rc.19 → 5.0.0-rc.21 for two advisories: OAuth2/OIDC sign-in could fall back to matching an account by its upsert identity when the user lookup returned nothing (GHSA-w35m-cw7f-6fpm / CVE-2026-142372, critical), and the audit log's `brute_force_strategy` never locked out TOTP, one-time-code or recovery-code attempts (GHSA-7mpj-h8p2-6hxf / CVE-2026-140445, medium).** Lock-only upgrade; no migration, no API change. `mix.exs` now requires the patched release, so the lock can't resolve below it. ([#3632](https://github.com/The-Verscienta/kiln_cms/pull/3632) · [#3662](https://github.com/The-Verscienta/kiln_cms/pull/3662))
- **`ash` 3.39.2 → 3.40.0: a bulk update that fell back from atomic to stream skipped the read policies, updating and returning records the actor could not read (CVE-2026-141127, medium).** Lock-only upgrade; no migration. `mix.exs` now requires the patched release, so the lock can't resolve below it. ([#3632](https://github.com/The-Verscienta/kiln_cms/pull/3632) · [#3662](https://github.com/The-Verscienta/kiln_cms/pull/3662))
- **`ash` 3.40.0 → 3.40.1: an `authorize? true` calculation could read relationships loaded through an embedded or struct value without authorizing them (GHSA-xv53-f8w2-j667 / CVE-2026-118894, medium).** Lock-only upgrade; no migration. `mix.exs` now requires the patched release. ([#3721](https://github.com/The-Verscienta/kiln_cms/pull/3721))
- **`phoenix_live_view` 1.2.14 → 1.2.16: `dynamic_tag/1` could be made to inject attributes through its tag name (GHSA-j3px-pm98-mpw3 / CVE-2026-144442, medium).** Kiln passes it only the fixed names `h1`–`h6`; upgraded to clear the audit. No migration. ([#3721](https://github.com/The-Verscienta/kiln_cms/pull/3721))
- **The crawler-sighting table now caps the live rows one network (an IPv4 /16 or IPv6 /48) can create per engine at 256, so a spoofer can't fill it one address at a time; an over-cap client inherits the network's earliest grace clock instead of a fresh one.**
  Expand-safe migration (a nullable `network_hash` column and an index), no action needed; the cap is best-effort under concurrency and errs open.
  ([#3571](https://github.com/The-Verscienta/kiln_cms/pull/3571) · [long form](docs/changelog/v1.15.0.md#crawler-sighting-network-cap))
- **Accounts held after a database restore: `restore.sh` holds every staff account but one admin you name, and a held account can't sign in by any route until a standing platform admin approves it on Accounts, which emails a link to set a new password (covers the old passwords, passkeys and roles the GHSA-pqfq-cxvh-5563 fix left open).**
  Jobs restored with the database send held accounts no mail, push or notice. No migration; `restore.sh`'s new required variable is under Breaking. New instance-log event `restore_hold_approved`.
  ([#3575](https://github.com/The-Verscienta/kiln_cms/pull/3575) · [#3600](https://github.com/The-Verscienta/kiln_cms/pull/3600) · [#3601](https://github.com/The-Verscienta/kiln_cms/pull/3601) · [long form](docs/changelog/v1.15.0.md#restore-holds-staff-accounts))

## [1.14.1] - 2026-12-02

Long form: [docs/changelog/v1.14.1.md](docs/changelog/v1.14.1.md) —
the 1.14.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

A patch release that adds features, by the maintainer's choice: Time and Date and time form fields, and date and time limits, for booking forms. They ship one release after 1.14.0 so that a 1.14.0 node skips them instead of failing. Guide: [Build a booking request form](docs/forms.md#build-a-booking-request-form).

### Upgrade notes

- **Forms: add a Time or Date and time field only once every node runs 1.14.1; a node on 1.14.0 leaves such a field off the form and drops its value, even when it is required, and so does a rollback.**
  Switch those forms off before rolling back. No migration; the fields are kept.
  ([#3544](https://github.com/The-Verscienta/kiln_cms/pull/3544) · [long form](docs/changelog/v1.14.1.md#form-time-fields-upgrade))
- **Forms: set date and time limits only once every node runs 1.14.1; a node on 1.14.0 or earlier ignores them and accepts any real date or time, and so does a rollback.**
  Expand-only migration. The settings are kept, and apply again after you upgrade.
  ([#3548](https://github.com/The-Verscienta/kiln_cms/pull/3548) · [long form](docs/changelog/v1.14.1.md#form-date-limits-upgrade))

### Added

- **Forms: new Time and Date and time fields, next to the existing Date, so a form can take booking requests; visitors get their browser's own picker.**
  `GET /api/forms/:slug` can return the `type`s `time` and `datetime`, stored as `14:30` and `2026-12-01T14:30`; a value with a UTC offset is refused. No migration.
  ([#3544](https://github.com/The-Verscienta/kiln_cms/pull/3544) · [long form](docs/changelog/v1.14.1.md#form-time-fields))
- **Forms: Date, Time and Date and time fields can have limits: no past dates, an earliest and latest date and time, and a slot length; the server checks them all.**
  Each form can have a **Time zone**, used only for "no past dates"; if it's empty, the deployment's applies (UTC unless set). `GET /api/forms/:slug` adds `limits` to each field. Expand-only migration.
  ([#3548](https://github.com/The-Verscienta/kiln_cms/pull/3548) · [long form](docs/changelog/v1.14.1.md#form-date-limits))

## [1.14.0] - 2026-12-02

Long form: [docs/changelog/v1.14.0.md](docs/changelog/v1.14.0.md) —
the 1.14.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.14.md](docs/whats-new/v1.14.md).

### Upgrade notes

- **Run `mix kiln.reserved_paths` (in a release, `bin/kiln_cms eval 'KilnCMS.Release.reserved_paths()'`) to list pages slugged `developers`, `ready`, `setup`, `sign-in`, `sign-out`, `actor`, `ap`, `mcp` or `password-reset`, and path aliases under them: their built-in routes already served those URLs instead (#2898). Give each a new slug or alias.** No migration; read-only.
  ([long form](docs/changelog/v1.14.0.md#reserved-route-slugs-upgrade))
- **Collaborative editing: a collab token minted before this release names no session, and is still accepted with its old per-account behavior for this release only, at most 24 hours after the last old node stops (#2490).**
  Nothing to do; the next release refuses such tokens. No migration; rolling the pin back is safe.
  ([#3460](https://github.com/The-Verscienta/kiln_cms/pull/3460) · [long form](docs/changelog/v1.14.0.md#session-bound-sockets-upgrade))
- **Forms: add a field condition only once every node runs this release, and before rolling back untick Required on conditional fields that not every visitor should be asked (#2262).**
  An older node ignores conditions, so it shows every field and refuses a submission that left a required hidden field blank. Expand-only migration.
  ([#3480](https://github.com/The-Verscienta/kiln_cms/pull/3480) · [long form](docs/changelog/v1.14.0.md#form-field-conditions-upgrade))
- **Security alerts: before rolling back past this release, run `bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices()'` on a node still on it, and again just before the last such node stops; v1.13.0 cannot load a pending platform notice, so it fails ten logged attempts, re-queued for a day, and never sends it (#2811, #3496, #3509).**
  It exits 1 when a notice could not be delivered; for those, the SQL in the long form stops v1.13.0's retries. No migration.
  ([long form](docs/changelog/v1.14.0.md#platform-notice-rollback))
- **Backups: every platform admin is now emailed about failed and partly off-site backups by default, cron's included once History imports them (within 48 hours of finishing, up to one import interval late); each can choose Every run or Off under Your settings (#2229).**
  Before rolling back, drain the `mail` queue of `KilnCMS.Backups.Report*` jobs. Expand-only migration.
  ([#3497](https://github.com/The-Verscienta/kiln_cms/pull/3497) · [long form](docs/changelog/v1.14.0.md#backup-reports-upgrade))
- **Scanner guard: automatic block rules created before the upgrade, or by an old node during a rolling deploy, keep raising `blocked_ip` until they expire (60 minutes by default, at most 7 days); remove one on `/editor/ip-blocks` to stop it sooner (#2810).**
  Additive migration, `ip_block_rules.source`, not backfilled. Rolling the pin back is safe.
  ([long form](docs/changelog/v1.14.0.md#scanner-guard-rule-source-upgrade))
- **Crawler telemetry: DuckDuckBot claims outside DuckDuckGo's list now report `reason="not_listed"` on `kiln_cms_delivery_unverified_crawler_count` instead of `reason="failed"`; update dashboards and alerts that read `{engine="duckduckgo",reason="failed"}` (#2852).**
  Additive migration (`crawler_sightings`) with an hourly prune job; rolling the pin back is safe.
  ([long form](docs/changelog/v1.14.0.md#crawler-claim-evidence-upgrade))
- **Sign-in and rate-limit budgets: during a rolling deploy old and new nodes count each client on separate rows, so a budget can admit up to twice its limit for the windows the mixed period covers; a single-node restart instead resets every active budget and sign-in pause once (#3501).**
  No migration, nothing to do; rolling the pin back splits the same way once.
  ([long form](docs/changelog/v1.14.0.md#client-key-hmac-upgrade))
- **The first boot of this release, and every later boot with a migration pending, dumps the database into `BACKUP_DIR` before migrating; boot takes longer with database size, and the backup is lost at the next restart where `BACKUP_DIR` is on the container's disk, as on Fly and Render (#2228).**
  Mount a volume at `BACKUP_DIR` or set `BACKUP_BEFORE_MIGRATE=false`; with `BACKUP_DATABASE_URL`, the image needs `psql`, and a replica needs `GRANT pg_monitor`. No migration; rolling the pin back is safe.
  ([#3528](https://github.com/The-Verscienta/kiln_cms/pull/3528) · [long form](docs/changelog/v1.14.0.md#pre-migrate-backup-upgrade))
- **Pre-migrate backups: a boot relies only on its own `.keep` or yours, deletes only its own untouched one, and never replaces a backup it picked with a new dump; a marker it can't make or read back stops the boot (#2228).**
  If the log warns a backup can't be pinned, run the command it prints to keep it. Nothing uses the new holds yet. Expand-only migration; rolling the pin back is safe.
  ([#3543](https://github.com/The-Verscienta/kiln_cms/pull/3543) · [long form](docs/changelog/v1.14.0.md#backup-keep-owners-upgrade))
- **Forms: update every node before setting a redirect; v1.13.0 ignores it and shows the success message, both during a rolling deploy and after a rollback (part of #2264).**
  The migration only adds things. Rolling back the app keeps the redirects and lists; rolling back the migration deletes both.
  ([#3549](https://github.com/The-Verscienta/kiln_cms/pull/3549) · [long form](docs/changelog/v1.14.0.md#form-redirects-upgrade))
- **Multi-site installs without `KILN_CONSOLE_HOST`: set it before upgrading if platform admins grant roles, create API keys, invite people, or change mail, billing, backup destinations, schedules or organizations; until it is set, those actions are refused (GHSA-gv49-8r5g-25rp).**
  Single-site installs, and installs with `KILN_CONSOLE_HOST` set, are unaffected. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.14.0.md#console-origin-power-upgrade))
- **A database restore with `scripts/restore.sh db` now ends every session, sign-in link, API key and invitation stored in the restored database, so expect everyone to sign in again and reissue API keys (GHSA-pqfq-cxvh-5563).**
  Passwords, passkeys and roles still come back as they were in the backup; review accounts after a restore. No migration.
  ([long form](docs/changelog/v1.14.0.md#restore-ends-stored-access-upgrade))

### Breaking

- **Breached passwords: an account that administers several sites is held to the strictest policy among them whenever its password is set, on any site's host, so a site's Off no longer stops the lookup (or a Block refusal) for someone who also administers a site that checks (#2408).**
  A platform admin answers to every site, the operator default standing in for a site with no saved policy. No migration.
  ([#3434](https://github.com/The-Verscienta/kiln_cms/pull/3434) · [long form](docs/changelog/v1.14.0.md#breached-password-strictest-admin-sites))
- **The visual-editing bridge socket `/ws/bridge` refuses an `api_key` that does not authenticate instead of connecting it as anonymous (#2870): a dead `kiln_` key always, any other value unless `KILN_API_REJECT_INVALID_BEARER=false`.**
  A page whose `data-kiln-api-key` is revoked or expired loses live push even on published documents; `bridge.js` logs one console warning when it gives up. No migration.
  ([long form](docs/changelog/v1.14.0.md#bridge-socket-refuses-bad-api-key))
- **A deploy whose pre-migrate backup fails no longer boots: `bin/migrate` exits 1 before any migration, unless `BACKUP_BEFORE_ALLOW_FAILURE=migrate` (#2228).**
  Blocks on a server newer than the image's `pg_dump` (18 since #3530), a read-only root file system without a volume at `BACKUP_DIR`, or a full disk, among others. No migration.
  ([#3528](https://github.com/The-Verscienta/kiln_cms/pull/3528) · [long form](docs/changelog/v1.14.0.md#pre-migrate-backup-blocks))
- **On a multi-site install without `KILN_CONSOLE_HOST`, platform-admin power allows only writes that reduce power, and no reads of other accounts' personal data (GHSA-gv49-8r5g-25rp).**
  Role grants, API keys, invitations, mail, billing, backup destination and schedule changes and organization edits are refused until it is set; platform pages say so. See ADR 0093.
  ([long form](docs/changelog/v1.14.0.md#console-origin-power))

### Known issues

- **A document published again within seconds of its last publish can keep serving the earlier version.** Affects any site: a second publish or edit that lands while the first fire job is still running is dropped as a duplicate, so delivery, search and embeddings keep the older text. Until it is fixed, publish the document once more after a minute, or run `mix kiln.refire_all`.
  ([#3360](https://github.com/The-Verscienta/kiln_cms/issues/3360))

- **In the Presentation console, an unsaved edit to a block is lost when you open another block and come back.** Affects anyone editing in the Presentation console; the next keystroke writes the saved text back over the edit. Save each block before opening the next one.
  ([#3376](https://github.com/The-Verscienta/kiln_cms/issues/3376))

- **Unsaved edits in a related-record card are lost when you trash the page or use Publish changes or the Publish confirm.** Affects reference fields with "Let editors edit the related record here"; only Save and workflow steps save the cards first. Save the cards (or press Save) before trashing or publishing.
  ([#3256](https://github.com/The-Verscienta/kiln_cms/issues/3256))

- **Video, audio and file blocks in a newsletter email link nowhere.** Affects every newsletter campaign with such blocks: the email carries relative `/media/...` links. Until it is fixed, link the file's full URL in a text block instead.
  ([#3290](https://github.com/The-Verscienta/kiln_cms/issues/3290))

- **Restoring a version saved before a custom field was renamed leaves that field empty.** Affects version restore and release rollback after a field rename; the old key is dropped with a log warning. Copy the value from the version compare before restoring and re-enter it afterwards.
  ([#3371](https://github.com/The-Verscienta/kiln_cms/issues/3371))

- **A site whose custom domain was saved with capital letters is unreachable on that domain.** Affects site admins on multi-site installs; requests fall back to the default site, or are refused under strict host matching, with no error at save. Enter the custom domain in lower case.
  ([#3281](https://github.com/The-Verscienta/kiln_cms/issues/3281))

- **After a site's slug or custom domain changes, published pages keep linking to the old host.** Affects bylines and other absolute URLs in fired artifacts until each document is published again. Run `mix kiln.refire_all` after the change.
  ([#3282](https://github.com/The-Verscienta/kiln_cms/issues/3282))

- **A site storage profile on a region ExAws doesn't know (Backblaze B2 `us-west-004`, Wasabi `us-central-1`) fails on every upload and read; keep such sites on the instance's storage until the fix.**
  ([#3085](https://github.com/The-Verscienta/kiln_cms/issues/3085) · [long form](docs/changelog/v1.13.0.md#site-storage-unknown-region))

- **A page opened at its path alias shows no reference byline and leaves inherited (`:fallback`) fields blank, though the same page at its slug shows both; link to the slug where that matters.**
  ([#3193](https://github.com/The-Verscienta/kiln_cms/issues/3193) · [long form](docs/changelog/v1.13.0.md#alias-page-bylines-fallback))

- **A release preview shows a fragment's currently published body, not the version the same release will publish; open the target's own entry in the preview to review it.**
  ([#3289](https://github.com/The-Verscienta/kiln_cms/issues/3289) · [long form](docs/changelog/v1.13.0.md#release-preview-fragments))

- **With many Hex plugins and a hex.pm that stays slow, the same plugins at the end of the list read Unknown on every plugin check; check those on hex.pm by hand.**
  ([#3165](https://github.com/The-Verscienta/kiln_cms/issues/3165) · [long form](docs/changelog/v1.13.0.md#plugin-health-tail-packages-unknown))

- **After `mix kiln.import.content`, body images still load from the old site.** Affects envelope imports with a media manifest: those images are never copied, and media usage doesn't track them. Keep the old site's media online, or re-upload and re-insert those images.
  ([#3326](https://github.com/The-Verscienta/kiln_cms/issues/3326))

- **A form field named `slug` stores the form's own slug instead of the visitor's answer.** Affects any form with a field whose machine name is `slug`. Rename the field (for example to `page_slug`).
  ([#3273](https://github.com/The-Verscienta/kiln_cms/issues/3273))

- **On a site with its own storage bucket, its logo and images don't show on form thank-you and error pages or on `/newsletter`.** Affects sites with a site storage profile: those pages' policy doesn't allow the bucket. No workaround short of serving those images from the instance's storage.
  ([#3266](https://github.com/The-Verscienta/kiln_cms/issues/3266))

- **A large video uploaded to a server with a slow upload link never finishes processing.** Affects instances on S3 where stripping and re-uploading the file takes over 10 minutes; every retry is killed the same way. Upload a smaller or pre-stripped file, or from a host with a faster uplink.
  ([#3337](https://github.com/The-Verscienta/kiln_cms/issues/3337))

- **`scripts/restore.sh` with a remote `RESTORE_DATABASE_URL` creates the database on the local default server, and the drill's closing `dropdb` hint points there too.** Affects operators restoring to another host. Create the target database on that server yourself first, and drop the drill database with a connection to the target server.
  ([#3329](https://github.com/The-Verscienta/kiln_cms/issues/3329))

- **Sending a map as a gallery, accordion, FAQ or how-to block's title crashes the content editor for the editor who sent it.** Only a hand-crafted change or a client sending JSON values can do this; it can't be saved, and other editors are unaffected. Reload the editor.
  ([#3557](https://github.com/The-Verscienta/kiln_cms/issues/3557))

- **In the form builder, dismissing a "Saved." message puts unsaved inputs back to their stored values, and the next save stores the old values.** Affects admins editing a form's settings tabs. Save before dismissing a message, or dismiss it before typing.
  ([#3552](https://github.com/The-Verscienta/kiln_cms/issues/3552))

- **After a form entry is stored, a database failure or a very slow read can still show the visitor an error page or a timeout.** Affects embedded forms and forms with a redirect; the entry is kept, so a visitor who sends the form again creates a duplicate. Check Entries for duplicates after a database incident.
  ([#3550](https://github.com/The-Verscienta/kiln_cms/issues/3550))

- **A visual-editing bridge connection keeps streaming draft updates after the API key that opened it expires.** Affects `/ws/bridge` connections opened with an expiring editor key; revoking a key closes them, and any new connection is refused. Revoke a key instead of letting it expire if open connections must stop at once.
  Fixed in [Unreleased]. ([#3521](https://github.com/The-Verscienta/kiln_cms/issues/3521))

- **On a multi-node deployment, a document's API artifact, sync, feeds and newsletters can show its previous body for up to an hour after an edit.** Only nodes that served the document before the edit are affected; unpublished documents are never served. Run `mix kiln.refire_all` or restart the nodes if it matters sooner.
  ([#3433](https://github.com/The-Verscienta/kiln_cms/issues/3433))

- **WordPress, Ghost and envelope imports drop an image that shares its paragraph with text or another image, alt text included.** Affects HTML imports; images alone in their paragraph import as image blocks. Check imported pages for missing inline images and add them as image blocks.
  ([#3407](https://github.com/The-Verscienta/kiln_cms/issues/3407))

- **Followers on other servers may keep showing an older version of a federated document after a second edit.** Affects federation with receivers that deduplicate activities by id, as many ActivityPub servers do. Edits after the first one may not reach them; no workaround.
  ([#3401](https://github.com/The-Verscienta/kiln_cms/issues/3401))

- **Saving an account's site audiences overwrites changes another admin, billing or an approval made since the page loaded.** Affects platform admins on the Accounts page. Reload the page right before changing audiences.
  ([#3394](https://github.com/The-Verscienta/kiln_cms/issues/3394))

- **In a collaborative-editing room, a viewer who isn't typing never times out for being idle, and every open tab saves the rich text on each remote edit.** Affects collaborative editing with several tabs open on one document; suspected from the code, not yet confirmed in a browser. Close tabs you aren't using.
  ([#3462](https://github.com/The-Verscienta/kiln_cms/issues/3462))

### Added

- **RankScore: a new in-tree overlay, `projects/rankscore`, imports articles generated by RankScore as posts, as drafts or published; it does nothing until a site activates it.**
  Its two tables are its own, so a core build gets no migration; rolling the pin back is safe.
  ([#3536](https://github.com/The-Verscienta/kiln_cms/pull/3536) · [long form](docs/changelog/v1.14.0.md#rankscore-import))
- **Password policy: a site can also check its administrators' passwords against known breaches as they sign in, off by default; under Block a breached one is sent to reset by email, under Warn the admin signs in with a warning (#2407).**
  `POST /api/auth/sign_in` gains a `403` `password_reset_required`; it and `POST /api/auth/sign_in/verify` an additive `password_breach` field (#3435). A sign-in pause that blocked attempts fill mails the owner to choose a new password, on a six-hour window of its own (#3470). Expand-only migration; rolling the pin back is safe.
  ([#3434](https://github.com/The-Verscienta/kiln_cms/pull/3434) · [#3469](https://github.com/The-Verscienta/kiln_cms/pull/3469) · [long form](docs/changelog/v1.14.0.md#breached-password-sign-in-check))
- **Backups: `bin/backup` in a release and `mix kiln.backup.*` in a checkout list backups, start one and optionally wait for it, re-check a backup's files, report what retention would delete, and import cron's backups, with `--json` output and exit codes 0, 1 and 2 (part of #2234).**
  `prune` only reports and `verify` records nothing. New image only; no migration, and rolling the pin back is safe.
  ([#3455](https://github.com/The-Verscienta/kiln_cms/pull/3455) · [long form](docs/changelog/v1.14.0.md#backup-cli))
- **Forms: a field can be shown or hidden based on earlier answers, set under Conditional logic in the builder; a hidden field is never required and the server drops whatever was sent for it (#2262).**
  `GET /api/forms/:slug` gains `fields[].condition` and a JSON submission's answer an additive `discarded` list. Condition values are public. Expand-only migration.
  ([#3480](https://github.com/The-Verscienta/kiln_cms/pull/3480) · [long form](docs/changelog/v1.14.0.md#form-field-conditions))
- **Forms: after a submission, a form can send visitors to a path, a full address on the site's main address, or a site its admins list (up to 16 exact origins); embeds show a Continue link (part of #2264).**
  A successful JSON answer can include `redirect_url`, which neither client follows. Use the final address: Chromium 149 blocked a same-site redirect that led to another origin in a small copy of the form setup.
  ([#3549](https://github.com/The-Verscienta/kiln_cms/pull/3549) · [long form](docs/changelog/v1.14.0.md#form-redirects))

- **Backups: a platform admin can download a backup's local files (each dump, media part and checksum file) from History, one file per click, through a one-minute link bound to their session and recorded in the instance security log as `backup_downloaded` before any byte is sent (part of #2225).**
  Refused while `KILN_CONSOLE_HOST` is unset and there is more than one organization. Shares the `:export` limit of 10 a minute. No migration; rolling the pin back is safe.
  ([#3471](https://github.com/The-Verscienta/kiln_cms/pull/3471) · [long form](docs/changelog/v1.14.0.md#backup-download))
- **Sessions: a platform admin can sign out every session on every site at once from `/editor/sessions`, confirmed by typing the server's host name and recorded in the instance security log; API keys keep working (#2491).**
  Browser sessions, remember-me, two-factor holds and app tokens all end. A site's own "Sign out everyone" now waits for sessions in use and gives up after two minutes. No migration; rolling the pin back is safe.
  ([#3486](https://github.com/The-Verscienta/kiln_cms/pull/3486) · [long form](docs/changelog/v1.14.0.md#sign-out-everyone-every-site))
- **Backups: a Log tab shows what each step of a backup recorded, filtered by level and redacted again when shown, with "View log" on each History row and a text download of the log (part of #2230).**
  Platform admins only; refused while `KILN_CONSOLE_HOST` is unset and there is more than one organization. The download shares the `:export` limit and is logged, not audited. No migration; rolling the pin back is safe.
  ([#3488](https://github.com/The-Verscienta/kiln_cms/pull/3488) · [long form](docs/changelog/v1.14.0.md#backup-log-viewer))
- **Backups: the Backups page and the Log tab follow a running backup about half a second after each change on clustered nodes, and the in-flight strip shows an approximate percent by steps (#3489, completes #2230).**
  The 3-second poll stays the source of truth and the fallback on unclustered nodes. No migration; rolling the pin back is safe.
  ([#3492](https://github.com/The-Verscienta/kiln_cms/pull/3492) · [long form](docs/changelog/v1.14.0.md#backup-live-progress))
- **Security alerts: a verified API key over the `media_render`, `preview_api`, `unlock` or `feed_join` limit now raises `api_key_rate_limited`; `docs` still does not (#2809).**
  A refused feed connect is still a `200` `busy`. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.14.0.md#api-key-rate-limit-more-buckets))
- **Security alerts: turning off a platform alert sends every platform admin, the one who saved included, a notice by bell and email that cannot be muted; a notice that cannot be written fails the save (#2811).**
  No webhook, no summary. No migration; see the upgrade note before rolling back.
  ([long form](docs/changelog/v1.14.0.md#platform-alert-off-notice))
- **Backups: a report after each backup, by email to the platform admins who choose it (failures only by default, every run, or off) and in the bell for every failed or partly off-site run, with a "recovered" email when a failed backup is resumed and succeeds (part A of #2229).**
  Queued in the same transaction as the run's outcome, ids only; content is redacted and display-sanitized. Re-sends are not reported.
  ([#3497](https://github.com/The-Verscienta/kiln_cms/pull/3497) · [long form](docs/changelog/v1.14.0.md#backup-reports))
- **Backups: the alarm names a configured destination no succeeded backup has reached within each component's threshold, on the Backups panel, the Overview strip and the Schedule tab, for platform admins (part of #2229).**
  `status/0` gains `destinations_stale`. A stored destination whose media goes only through cron alarms until an in-app schedule covers media. No migration; rolling the pin back is safe.
  ([#3500](https://github.com/The-Verscienta/kiln_cms/pull/3500) · [long form](docs/changelog/v1.14.0.md#backup-destination-freshness))
- **Sessions: signing out everyone on every site now sends every platform admin, the one who ran it included, a notice by bell and email, and leaves an entry naming no one in each site's own security log; a notice that cannot be written signs nobody out (#3487).**
  The Accounts page points platform admins at it. No migration; see the platform-notice upgrade note before rolling back.
  ([long form](docs/changelog/v1.14.0.md#sign-out-everyone-every-site-trace))
- **Security alerts: a drain delivers the pending platform notices now, before a rollback to v1.13.0 (`KilnCMS.Release.drain_platform_notices/1`, `mix kiln.security.drain_platform_notices`, `--dry-run` to list) (#3509).**
  Each notice once, through the trigger's own delivery, as the `:operator` system actor; failed and day-old ones are skipped and reported. No migration.
  ([long form](docs/changelog/v1.14.0.md#platform-notice-drain))
- **Backups: each in-app schedule can ping a dead-man's-switch check (healthchecks.io and the like) after its scheduled backups, the URL on success and `<url>/fail` on a failed or partly off-site one, with the last ping on its card; `BACKUP_PING_URL` stays cron's (part B, completes #2229).**
  Platform admins only; the URL is SSRF-checked on save and on every request, and masked as a credential. Expand-only migration; before rolling back, drain `KilnCMS.Backups.PingWorker` jobs.
  ([#3517](https://github.com/The-Verscienta/kiln_cms/pull/3517) · [long form](docs/changelog/v1.14.0.md#backup-schedule-ping-url))
- **A database backup before release migrations at boot, pinned by a `.keep` until they succeed and reused on a restart or when one just finished; Security posture gains Backups before risky operations, Review while `BACKUP_BEFORE_ALLOW_FAILURE` is set (#2228).**
  Four `BACKUP_BEFORE_*` settings. No migration; rolling the pin back is safe.
  ([#3528](https://github.com/The-Verscienta/kiln_cms/pull/3528) · [long form](docs/changelog/v1.14.0.md#pre-migrate-backup))
- **Backups: holds that will keep the backup taken before Empty trash, or before deleting a form with submissions, out of retention until the operation succeeds or a platform admin releases it; nothing uses them yet (part of #2228).**
  Retention, the Backups page and the security log (`backup_hold_released`) already know them. New `KILN_BACKUP_HOLD_SWEEP_CRON`. Expand-only migration.
  ([#3543](https://github.com/The-Verscienta/kiln_cms/pull/3543) · [long form](docs/changelog/v1.14.0.md#backup-operation-holds))

- **Human verification: Cloudflare's Turnstile test keys now pass on a development machine (`test_keys: true` in `config/dev.exs`, honored only by a `:dev` or `:test` build with the built-in Turnstile and both test keys) (#2499).**
  A release ignores the setting and warns at boot. No migration.
  ([long form](docs/changelog/v1.14.0.md#challenge-dev-test-keys))

- **Editor: the Accessibility panel warns about a Video block that has a source but no captions track, in columns too; clicking the warning goes to the block, and to its Add captions button outside columns.**
  A warning, because a video with no sound, or with a transcript on the page, needs none. `kiln_plugin`'s `Kiln.Advisory.Body` gains two fields. No migration.
  ([#3537](https://github.com/The-Verscienta/kiln_cms/pull/3537) · [long form](docs/changelog/v1.14.0.md#video-captions-advisory))

- **Backups: `bin/backup preflight <stamp|id> [--components db,media] [--json]` (and `mix kiln.backup.preflight`) checks one backup in this backup directory before a manual restore with `scripts/restore.sh`; it restores nothing, is designed not to change anything, and checks a stamp's files without a database (part of #2226).**
  Exit 0 means only that the checks finished and the backup section is neither blocked nor incomplete. No migration; rolling the pin back is safe.
  ([#3560](https://github.com/The-Verscienta/kiln_cms/pull/3560) · [long form](docs/changelog/v1.14.0.md#backup-restore-preflight))

### Changed

- **Bot budgets: SeznamBot, MojeekBot and Storebot-Google count as search engines, checked by DNS; GoogleOther, AdsBot-Google, Naver's Yeti, Qwantbot, Sogou and a browser-shaped `(compatible; …bot)` crawler count as other bots, and Google-CloudVertexBot as an AI crawler (#2468).**
  No migration; rolling the pin back is safe.
  ([#3477](https://github.com/The-Verscienta/kiln_cms/pull/3477) · [long form](docs/changelog/v1.14.0.md#bot-classes-regional-engines))
- **Forms: the autoresponder writes to the first email field, in form order, that the submission filled in; before, a blank first email field meant no confirmation even when a later one was filled (#2262).**
  A field its condition hid is passed over, and its `[field:…]` token is blank. No migration.
  ([#3480](https://github.com/The-Verscienta/kiln_cms/pull/3480) · [long form](docs/changelog/v1.14.0.md#autoresponder-first-filled-email))
- **Backups: two SFTP destinations held back only by a missing Test now say so on the Destinations tab, "Press Test on both destinations to let them prune.", with a link to the how-to (#3428).**
  Shown only when a Test would clear the block. No migration.
  ([#3466](https://github.com/The-Verscienta/kiln_cms/pull/3466) · [long form](docs/changelog/v1.14.0.md#sftp-prune-test-hint))
- **Backups: an SFTP destination's path may hold spaces and `+ @ ,`, so a NAS share such as `/volume1/Backup Share/kiln` can be used (#3199).**
  ASCII only; `..`, `~`, `\`, control characters and a space at either end of a folder name are still refused. No migration; after a rollback, a destination whose path uses the new characters fails until its path is changed.
  ([#3425](https://github.com/The-Verscienta/kiln_cms/pull/3425) · [long form](docs/changelog/v1.14.0.md#sftp-path-spaces))
- **Backups: two SFTP destinations whose folders nest both prune once Kiln can tell they are different servers: both trust host keys of the same type that differ, and each has passed a Test since the later trust (#3200).**
  Press **Test** on both rows to clear "Not pruned". No migration.
  ([#3425](https://github.com/The-Verscienta/kiln_cms/pull/3425) · [long form](docs/changelog/v1.14.0.md#sftp-distinct-servers-prune))
- **Security alerts: a request refused by a temporary rule the scanner guard added is still logged but no longer raises `blocked_ip`, so `security.blocked_ip` webhooks get fewer deliveries; an admin's rule alerts as before, with an unchanged payload (#2810).**
  The setting is renamed **Requests from blocked addresses**. `IpBlocklist.match/2` returns the rule's source; `BlockedIpAlert.note/4` is now `note/5`.
  ([long form](docs/changelog/v1.14.0.md#scanner-guard-refusals-no-alert))
- **Security alerts: a notice that kinds were turned off names each as its checkbox does ("Turned off: Account locked out."), in email and Slack, and the Platform alerts section links its guide (#3495).**
  Webhook JSON `kinds` is unchanged. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.14.0.md#notice-names-setting-labels))
- **Backups: a run's `origin` now loads a value this release doesn't know as a foreign set, kept and never pruned or acted on, so the next release's rescanned sets don't break this one's backup history (part of #2225).**
  No migration; rolling the pin back is safe.
  ([#3523](https://github.com/The-Verscienta/kiln_cms/pull/3523) · [long form](docs/changelog/v1.14.0.md#backup-run-origin-known-atom))
- **Backups: the lock's step is a `KnownAtom`, so a step a later release adds no longer breaks reads of the lock after a rollback; this release's step job waits for a node that knows it, then cancels, and the strip shows "Working" (prep for #2225).**
  No migration; rolling the pin back is safe.
  ([#3524](https://github.com/The-Verscienta/kiln_cms/pull/3524) · [long form](docs/changelog/v1.14.0.md#backup-lock-step-known-atom))

- **Human verification: when the provider's script cannot load, the widget also says "If you use a content blocker, allow …" with the provider's hosts; a widget's own error does not (#2499).**
  Not in the form schema or the API's widget metadata. No migration.
  ([long form](docs/changelog/v1.14.0.md#challenge-blocker-hint))

### Fixed

- **Accessibility and SEO panels: the heading checks now judge the outline the page renders, including the titles of gallery, accordion, FAQ, how-to and newsletter signup blocks.**
  New warnings: a first heading at H3 or deeper, and an H1 in the body, under the page title's H1. Plugin checks can read it as `Kiln.Advisory.Body.outline`. No migration.
  ([#3538](https://github.com/The-Verscienta/kiln_cms/pull/3538) · [long form](docs/changelog/v1.14.0.md#heading-outline))
- **Accessibility and SEO panels: a long page whose headings are inside a rich text block stored as HTML is no longer reported as having no headings.**
  Skipped levels, empty headings, renamed anchors and the keyphrase check now see them too. No migration.
  ([#3535](https://github.com/The-Verscienta/kiln_cms/pull/3535) · [long form](docs/changelog/v1.14.0.md#legacy-html-headings))
- **Backups: the image's `pg_dump` is now 18, so in-app backups work on Postgres 18 servers such as Railway's pgvector template (#3529).**
  `postgresql-client-18` dumps every server back to 9.2; only "older than the server" ever refused. No migration; rolling the pin back is safe.
  ([#3530](https://github.com/The-Verscienta/kiln_cms/pull/3530) · [long form](docs/changelog/v1.14.0.md#postgres-client-18))
- **Sessions: clicks inside a component (the notification bell, reference pickers) now count as activity for a site's idle timeout, and the sign-out buttons say they also close open collaborative-editing rooms (#3464, part of #2491).**
  The "sign out everyone" watermark now lasts the longest sign-in lifetime (30 days today). No migration.
  ([#3476](https://github.com/The-Verscienta/kiln_cms/pull/3476) · [long form](docs/changelog/v1.14.0.md#idle-component-activity))
- **JSON fields: a valid value is no longer refused as "took too long to check against the schema" when building its JSON Schema is slow on a cold or busy node (#3063).**
  The 1-second deadline now covers only checking the value. No migration.
  ([long form](docs/changelog/v1.14.0.md#field-schema-deadline))
- **Markdown: an image that shares its line with text or another image, or sits in a list, quote or table, is kept as a link to the picture labelled with its alt text instead of vanishing (#2771).**
  A 1.13.0 known issue. Standalone images still become image blocks. No migration.
  ([long form](docs/changelog/v1.14.0.md#markdown-inline-image))
- **Accessibility and SEO panels: the missing-alt-text check now reports gallery images, and no longer flags an image marked decorative in the media library, as the publish gate already did.**
  If the decorative lookup fails, every blank alt is reported. `Kiln.Advisory.Body` gains `undescribed_images`. No migration.
  ([#3539](https://github.com/The-Verscienta/kiln_cms/pull/3539) · [long form](docs/changelog/v1.14.0.md#advisory-alt-text-matches-gate))
- **Slack webhooks: a message whose stored payload names no site, such as a test ping queued by a 1.9 node mid-deploy, names the endpoint's site instead of `-` (#2797).**
  No migration; the ledger row is unchanged.
  ([long form](docs/changelog/v1.14.0.md#slack-missing-site-name))

- **Custom fields: on a plugin field type whose `graphql_kind/1` is `:int`, `:float`, `:boolean` or `:date`, a filter operand that is a value of that kind compares as that value, so `gt=9` finds `10` and `eq` matches a stored number (#2855).**
  Every other operand, and the text operators, compare as text as before; nothing that answered `200` is refused. No migration.
  ([long form](docs/changelog/v1.14.0.md#plugin-typed-filters))

- **Duplicating a text block in the content editor no longer saves the copy empty (#2778).**
  The copy's text is kept by save and autosave, and is independent of the original. This was a 1.13.0 known issue.
  ([long form](docs/changelog/v1.14.0.md#duplicate-rich-text-body))

- **Console fixes: Edit on an automation rule another admin deleted no longer crashes; analytics names admin-defined types on every site; a refused calendar drag puts the chip back; and the field, claim-checking, billing and live-document takeover forms keep what they should (#2786).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.14.0.md#console-small-defects-2))
- **Switching a custom field's localization to or from `:fallback`, or deleting a `:fallback` field, re-fires the type's published locale variants, so their artifacts show the inherited value at once (#2905).**
  Before, they kept the old answer until their next publish or the next fallback chain save. No migration.
  ([long form](docs/changelog/v1.14.0.md#fallback-mode-refire))

- **A page slug, path alias or content type segment that a built-in route such as `/developers`, `/ready` or `/sign-out` already answers is refused with the reserved-slug error, instead of being saved and never served (#2898).**
  A 1.13.0 known issue. Installed plugins' public routes are reserved too; a test now keeps the list in step with the router.
  ([long form](docs/changelog/v1.14.0.md#reserved-route-slugs))

- **Publishing a draft from the content list, the bulk bar or a release now shows its scheduled unpublish date first (#2892).**
  The row, the bulk Publish confirm and the release's item list name the date and what happens then. A 1.13.0 known issue.
  ([long form](docs/changelog/v1.14.0.md#publish-shows-unpublish-date))

- **A counted read that the actor is refused now returns the refusal instead of raising an internal `Ash.Error.Framework` error (#2934).**
  It works around an Ash defect in the count query. The JSON:API, GraphQL and MCP counts were never affected. No migration.
  ([long form](docs/changelog/v1.14.0.md#counted-read-refusal))

- **A refused `custom_where` over MCP or JSON:API names its keys in snake_case (`custom_filter`, `date_time`, `not_eq`), not GraphQL's `customFilter`, `dateTime`, `notEq` (#2913).**
  GraphQL's messages are unchanged. No migration.
  ([long form](docs/changelog/v1.14.0.md#custom-where-error-spelling))

- **`mix kiln.gen.plugin` registers an overlay plugin in `projects/<name>/project.exs` instead of the core's tracked `config/config.exs`, and its notice covers activation and each content type's search-vector migration (#2910).**
  The field type's commented `handle_input_event/3` example now compiles cleanly once uncommented. No migration.
  ([long form](docs/changelog/v1.14.0.md#gen-plugin-overlay-config))

- **Backups: when two SFTP servers' host keys change in the same 15-minute window, the admins get an alert for each, not only the first (#3201).**
  No migration; rolling the pin back is safe.
  ([#3425](https://github.com/The-Verscienta/kiln_cms/pull/3425) · [long form](docs/changelog/v1.14.0.md#host-key-alert-per-destination))

- **Fields admin: the editor input choices for a plugin field type now follow every setting of the field, so the page offers exactly the inputs the save accepts (#2883).**
  Before, the page asked the type with only a few settings and could show a choice the save refused, or hide one it took. No migration.
  ([long form](docs/changelog/v1.14.0.md#plugin-widgets-full-definition))

- **Change feed: a published event is no longer lost to this node's live editor views and relay when a database connection exits mid-publish (#2938).**
  SSE streams still hide such an event. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.14.0.md#feed-relay-exit))

- **Backups: a cron backup that History recorded as Failed "Interrupted" is corrected, once, when its stamp turns out complete (#2846).**
  The importer's summary gains a `reevaluated` count, and retention's `pruned` mark now locks the row it marks. No migration; rolling the pin back is safe.
  ([#3447](https://github.com/The-Verscienta/kiln_cms/pull/3447) · [long form](docs/changelog/v1.14.0.md#reevaluate-interrupted-import))

- **Form notifications, form autoresponders and automation email skip an address on the instance-wide or the site's suppression list when they send (#3051).**
  The job completes unsent and logs why, never the address; an unreadable list retries it. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.14.0.md#send-time-suppression-forms-automation))

- **Mentions: on any site but the default one, an account with no site membership (someone removed from their only site included) is no longer suggested, resolved or mailed by an `@` mention; a platform admin still is (#3047). A roster that can't be read is now logged and shown in the comment box (#3052).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.14.0.md#mention-roster-scoping))

- **Erasing an account now takes its address off the instance mail suppression list and every site's list, whatever its case (#3036).**
  Before, an erased person's hard-bounced address stayed listed until an admin removed it. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.14.0.md#erasure-drops-suppressions))

- **An IP block rule added or removed, or a site's new slug or custom domain, takes effect on a node's next request, instead of the old answer being cached for up to a minute (five for an old host) when a lookup straddled the save (#2972).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.14.0.md#cache-fill-after-bust))

### Security

- **Without `KILN_CONSOLE_HOST`, a site's injected head or footer code could act with a visiting platform admin's session on multi-site installs (GHSA-gv49-8r5g-25rp, high).**
  Fixed by the Breaking change above.
  ([long form](docs/changelog/v1.14.0.md#console-origin-power-security))

- **Sessions, API keys and used reset links ended after a backup no longer work again after restoring it (GHSA-pqfq-cxvh-5563, high; partial).**
  `restore.sh` ends stored access, and a token or link counts only while its stored record is live. Passwords, passkeys and roles are not yet covered.
  ([long form](docs/changelog/v1.14.0.md#restore-ends-stored-access))

- **A crafted XML document, from an XLIFF or WordPress import or an S3 endpoint's response, can no longer exhaust the node's atom table and stop it (GHSA-pm2f-338g-wf68, high).**
  ([long form](docs/changelog/v1.14.0.md#xml-atom-budget))

- **Sign-in alert mails escape the site name, so a default-site admin can't add links or images to mail sent to other accounts (GHSA-rwmj-grpp-7943, medium).**
  ([long form](docs/changelog/v1.14.0.md#sign-in-alert-escape))

- **Removing an account's last site membership lowers its account-wide role to viewer and ends a temporary role below admin, so it can't regain an editor role on the default site (GHSA-5j4p-6v5v-r967, medium).**
  ([long form](docs/changelog/v1.14.0.md#last-membership-lowers-role))

- **Smart 404 blocking: a spoofed search-engine claim rotating through the addresses of one IPv6 `/64` is counted once another address there has failed its DNS check or left its reverse zone silent (#2838).**
  Only with `KILN_SCANNER_BLOCKING` on; verified crawlers stay exempt, IPv4 is unchanged. No migration; rolling the pin back is safe.
  ([#3449](https://github.com/The-Verscienta/kiln_cms/pull/3449) · [long form](docs/changelog/v1.14.0.md#scanner-guard-ipv6-rotation))

- **Smart 404 blocking: a DuckDuckBot claim outside DuckDuckGo's list counts only once a list fetched at least a day after the instance first saw it still leaves it out (#2852), and an IPv6 `/64` sending DuckDuckBot claims counts each one past the first `threshold` of a window (#3450).**
  Only with `KILN_SCANNER_BLOCKING` on; the rate limiter's charges are unchanged. One additive migration.
  ([long form](docs/changelog/v1.14.0.md#crawler-claim-evidence))

- **Smart 404 blocking: an IPv4 address sending DuckDuckBot claims no list can answer counts each one past the first `threshold` of a window (#3503), and an unanswered forward DNS query keeps the exemption only for the engine's documented crawl hosts, else counting and marking an IPv6 `/64` like an unanswered reverse query (#3451).**
  Only with `KILN_SCANNER_BLOCKING` on; verification and the rate limiter are unchanged. No migration; rolling the pin back is safe.
  ([#3534](https://github.com/The-Verscienta/kiln_cms/pull/3534) · [long form](docs/changelog/v1.14.0.md#crawler-forward-error-crawl-hosts))

- **Signing out one session now also closes that session's collaborative-editing rooms (`/ws/collab`) and a `/ws/gql` socket opened with its token, which before stayed open after idle expiry, "Sign out everyone", the browser's own Sign out or a sign-out from Active sessions (#2490).**
  A `/ws/gql` document sent after a sign-out the socket missed is refused with `extensions.code: "unauthenticated"`. No migration, no setting.
  ([#3460](https://github.com/The-Verscienta/kiln_cms/pull/3460) · [long form](docs/changelog/v1.14.0.md#session-bound-sockets))

- **A GraphQL subscription socket (`/ws/gql`) now closes when its token expires or is revoked, within 30 seconds, even if it sends no documents and the sign-out's close never reached it (#3463).**
  One primary-key token read per signed-in socket every 30 seconds. No migration, no setting.
  ([long form](docs/changelog/v1.14.0.md#gql-subscription-recheck))

- **Rate-limit counters and crawler sightings now store each client address or account key as an HMAC under a key derived from `SECRET_KEY_BASE`, not a plain SHA-256 that a database dump, backup or staging clone could be reversed from by trying every IPv4 address (#3501).**
  Rotating `SECRET_KEY_BASE` now also restarts every budget, sign-in pause and crawler sighting. No migration.
  ([long form](docs/changelog/v1.14.0.md#client-key-hmac))

- **Human verification: during a provider outage that also stops the widget loading, a sign-in or registration that needs a check and arrives with no token now asks the provider whether it is up, and is let through within the outage bounds when it is not, instead of being refused until a submitted token fails (#2499).**
  At most one probe per node every 30 seconds, carrying only the secret and a fixed junk token; never for forms or a plugin's provider. `outage_probe: false` turns it off. No migration; rolling the pin back is safe.
  ([#3533](https://github.com/The-Verscienta/kiln_cms/pull/3533) · [long form](docs/changelog/v1.14.0.md#challenge-outage-probe))

## [1.13.2] - 2026-12-02

Long form: [docs/changelog/v1.13.2.md](docs/changelog/v1.13.2.md) —
the 1.13.2 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new in the 1.13 line, with examples and migration steps: [docs/whats-new/v1.13.md](docs/whats-new/v1.13.md).

A security release: five advisories fixed in 1.14.0 too. The known issues below are carried over from 1.13.1.

### Upgrade notes

- **Multi-site installs without `KILN_CONSOLE_HOST`: set it before upgrading if platform admins grant roles, create API keys, invite people, or change mail, billing, backup destinations, schedules or organizations; until it is set, those actions are refused (GHSA-gv49-8r5g-25rp).**
  Single-site installs, and installs with `KILN_CONSOLE_HOST` set, are unaffected. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.2.md#console-origin-power-upgrade))
- **A database restore with `scripts/restore.sh db` now ends every session, sign-in link, API key and invitation stored in the restored database, so expect everyone to sign in again and reissue API keys (GHSA-pqfq-cxvh-5563).**
  Passwords, passkeys and roles still come back as they were in the backup; review accounts after a restore. No migration.
  ([long form](docs/changelog/v1.13.2.md#restore-ends-stored-access-upgrade))

### Breaking

- **On a multi-site install without `KILN_CONSOLE_HOST`, platform-admin power allows only writes that reduce power, and no reads of other accounts' personal data (GHSA-gv49-8r5g-25rp).**
  Role grants, API keys, invitations, mail, billing, backup destination and schedule changes and organization edits are refused until it is set; platform pages say so. See ADR 0093.
  ([long form](docs/changelog/v1.13.2.md#console-origin-power))

### Known issues

- **A document published again within seconds of its last publish can keep serving the earlier version.** Affects any site: a second publish or edit that lands while the first fire job is still running is dropped as a duplicate, so delivery, search and embeddings keep the older text. Until it is fixed, publish the document once more after a minute, or run `mix kiln.refire_all`.
  ([#3360](https://github.com/The-Verscienta/kiln_cms/issues/3360))

- **A duplicated text block saves empty, though the editor still shows its text.** Affects editors who duplicate a rich-text block and then type anywhere before saving. Until it is fixed, add a new text block and paste the text instead of duplicating, or re-check the copy after saving.
  Fixed in 1.14.0. ([#2778](https://github.com/The-Verscienta/kiln_cms/issues/2778))

- **In the Presentation console, an unsaved edit to a block is lost when you open another block and come back.** Affects anyone editing in the Presentation console; the next keystroke writes the saved text back over the edit. Save each block before opening the next one.
  ([#3376](https://github.com/The-Verscienta/kiln_cms/issues/3376))

- **Unsaved edits in a related-record card are lost when you trash the page or use Publish changes or the Publish confirm.** Affects reference fields with "Let editors edit the related record here"; only Save and workflow steps save the cards first. Save the cards (or press Save) before trashing or publishing.
  ([#3256](https://github.com/The-Verscienta/kiln_cms/issues/3256))

- **Video, audio and file blocks in a newsletter email link nowhere.** Affects every newsletter campaign with such blocks: the email carries relative `/media/...` links. Until it is fixed, link the file's full URL in a text block instead.
  ([#3290](https://github.com/The-Verscienta/kiln_cms/issues/3290))

- **Restoring a version saved before a custom field was renamed leaves that field empty.** Affects version restore and release rollback after a field rename; the old key is dropped with a log warning. Copy the value from the version compare before restoring and re-enter it afterwards.
  ([#3371](https://github.com/The-Verscienta/kiln_cms/issues/3371))

- **A site whose custom domain was saved with capital letters is unreachable on that domain.** Affects site admins on multi-site installs; requests fall back to the default site, or are refused under strict host matching, with no error at save. Enter the custom domain in lower case.
  ([#3281](https://github.com/The-Verscienta/kiln_cms/issues/3281))

- **After a site's slug or custom domain changes, published pages keep linking to the old host.** Affects bylines and other absolute URLs in fired artifacts until each document is published again. Run `mix kiln.refire_all` after the change.
  ([#3282](https://github.com/The-Verscienta/kiln_cms/issues/3282))

- **A page slugged `developers`, `sitemap.xml`, `llms.txt`, `ready` or a few other built-in names saves, but its address shows the built-in page.** Affects editors choosing those slugs; nothing warns. Pick another slug or path alias.
  Fixed in 1.14.0. ([#2898](https://github.com/The-Verscienta/kiln_cms/issues/2898))

- **A site storage profile on a region ExAws doesn't know (Backblaze B2 `us-west-004`, Wasabi `us-central-1`) fails on every upload and read; keep such sites on the instance's storage until the fix.**
  ([#3085](https://github.com/The-Verscienta/kiln_cms/issues/3085) · [long form](docs/changelog/v1.13.0.md#site-storage-unknown-region))

- **A page opened at its path alias shows no reference byline and leaves inherited (`:fallback`) fields blank, though the same page at its slug shows both; link to the slug where that matters.**
  ([#3193](https://github.com/The-Verscienta/kiln_cms/issues/3193) · [long form](docs/changelog/v1.13.0.md#alias-page-bylines-fallback))

- **A release preview shows a fragment's currently published body, not the version the same release will publish; open the target's own entry in the preview to review it.**
  ([#3289](https://github.com/The-Verscienta/kiln_cms/issues/3289) · [long form](docs/changelog/v1.13.0.md#release-preview-fragments))

- **With many Hex plugins and a hex.pm that stays slow, the same plugins at the end of the list read Unknown on every plugin check; check those on hex.pm by hand.**
  ([#3165](https://github.com/The-Verscienta/kiln_cms/issues/3165) · [long form](docs/changelog/v1.13.0.md#plugin-health-tail-packages-unknown))

- **An image in the middle of a line of Markdown disappears, alt text included, with no error.** Affects Markdown to Blocks, `body_markdown` writes and imports that go through it. Put each image on its own line.
  Fixed in 1.14.0. ([#2771](https://github.com/The-Verscienta/kiln_cms/issues/2771))

- **After `mix kiln.import.content`, body images still load from the old site.** Affects envelope imports with a media manifest: those images are never copied, and media usage doesn't track them. Keep the old site's media online, or re-upload and re-insert those images.
  ([#3326](https://github.com/The-Verscienta/kiln_cms/issues/3326))

- **A form field named `slug` stores the form's own slug instead of the visitor's answer.** Affects any form with a field whose machine name is `slug`. Rename the field (for example to `page_slug`).
  ([#3273](https://github.com/The-Verscienta/kiln_cms/issues/3273))

- **On a site with its own storage bucket, its logo and images don't show on form thank-you and error pages or on `/newsletter`.** Affects sites with a site storage profile: those pages' policy doesn't allow the bucket. No workaround short of serving those images from the instance's storage.
  ([#3266](https://github.com/The-Verscienta/kiln_cms/issues/3266))

- **A large video uploaded to a server with a slow upload link never finishes processing.** Affects instances on S3 where stripping and re-uploading the file takes over 10 minutes; every retry is killed the same way. Upload a smaller or pre-stripped file, or from a host with a faster uplink.
  ([#3337](https://github.com/The-Verscienta/kiln_cms/issues/3337))

- **`scripts/restore.sh` with a remote `RESTORE_DATABASE_URL` creates the database on the local default server, and the drill's closing `dropdb` hint points there too.** Affects operators restoring to another host. Create the target database on that server yourself first, and drop the drill database with a connection to the target server.
  ([#3329](https://github.com/The-Verscienta/kiln_cms/issues/3329))

- **An admin who publishes a draft from the content list, the bulk bar or a release isn't shown the editor's scheduled unpublish date.** Affects sites where editors may not publish; the page later comes down at that date. Open the draft in the editor to check "Scheduled unpublish at" before approving it.
  Fixed in 1.14.0. ([#2892](https://github.com/The-Verscienta/kiln_cms/issues/2892))

### Security

- **Without `KILN_CONSOLE_HOST`, a site's injected head or footer code could act with a visiting platform admin's session on multi-site installs (GHSA-gv49-8r5g-25rp, high).**
  Fixed by the Breaking change above.
  ([long form](docs/changelog/v1.13.2.md#console-origin-power-security))

- **Sessions, API keys and used reset links ended after a backup no longer work again after restoring it (GHSA-pqfq-cxvh-5563, high; partial).**
  `restore.sh` ends stored access, and a token or link counts only while its stored record is live. Passwords, passkeys and roles are not yet covered.
  ([long form](docs/changelog/v1.13.2.md#restore-ends-stored-access))

- **A crafted XML document, from an XLIFF or WordPress import or an S3 endpoint's response, can no longer exhaust the node's atom table and stop it (GHSA-pm2f-338g-wf68, high).**
  ([long form](docs/changelog/v1.13.2.md#xml-atom-budget))

- **Sign-in alert mails escape the site name, so a default-site admin can't add links or images to mail sent to other accounts (GHSA-rwmj-grpp-7943, medium).**
  ([long form](docs/changelog/v1.13.2.md#sign-in-alert-escape))

- **Removing an account's last site membership lowers its account-wide role to viewer and ends a temporary role below admin, so it can't regain an editor role on the default site (GHSA-5j4p-6v5v-r967, medium).**
  ([long form](docs/changelog/v1.13.2.md#last-membership-lowers-role))

## [1.13.1] - 2026-12-01

Long form: [docs/changelog/v1.13.1.md](docs/changelog/v1.13.1.md) —
the 1.13.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new in the 1.13 line, with examples and migration steps: [docs/whats-new/v1.13.md](docs/whats-new/v1.13.md).

The known issues below are carried over from 1.13.0.

### Upgrade notes

- **Human verification: before upgrading, check on every node that it can look up its provider, with `/app/bin/kiln_cms rpc 'IO.inspect(KilnCMS.Webhooks.SafeUrl.resolve_pinned("https://challenges.cloudflare.com"))'` (reCAPTCHA: `https://www.recaptcha.net`); if a node can't, sign-ins and registrations that need a check are now refused there, not let through, unless its outage window was already open, and forms are held (GHSA-245r-j33x-hw5v).**
  An IPv6 address with no usable IPv6 source address ends the same way (general OS behavior, not reproduced). Emergency: `KILN_CHALLENGE_DISABLED=1` and a restart turn human verification off. Outage windows are per node, so a rolling deploy can mix old and new behavior. No migration.
  ([GHSA-245r-j33x-hw5v](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-245r-j33x-hw5v) · [#3545](https://github.com/The-Verscienta/kiln_cms/pull/3545) · [long form](docs/changelog/v1.13.1.md#challenge-local-checks-upgrade))

### Known issues

- **A document published again within seconds of its last publish can keep serving the earlier version.** Affects any site: a second publish or edit that lands while the first fire job is still running is dropped as a duplicate, so delivery, search and embeddings keep the older text. Until it is fixed, publish the document once more after a minute, or run `mix kiln.refire_all`.
  ([#3360](https://github.com/The-Verscienta/kiln_cms/issues/3360))

- **A duplicated text block saves empty, though the editor still shows its text.** Affects editors who duplicate a rich-text block and then type anywhere before saving. Until it is fixed, add a new text block and paste the text instead of duplicating, or re-check the copy after saving.
  ([#2778](https://github.com/The-Verscienta/kiln_cms/issues/2778))

- **In the Presentation console, an unsaved edit to a block is lost when you open another block and come back.** Affects anyone editing in the Presentation console; the next keystroke writes the saved text back over the edit. Save each block before opening the next one.
  ([#3376](https://github.com/The-Verscienta/kiln_cms/issues/3376))

- **Unsaved edits in a related-record card are lost when you trash the page or use Publish changes or the Publish confirm.** Affects reference fields with "Let editors edit the related record here"; only Save and workflow steps save the cards first. Save the cards (or press Save) before trashing or publishing.
  ([#3256](https://github.com/The-Verscienta/kiln_cms/issues/3256))

- **Video, audio and file blocks in a newsletter email link nowhere.** Affects every newsletter campaign with such blocks: the email carries relative `/media/...` links. Until it is fixed, link the file's full URL in a text block instead.
  ([#3290](https://github.com/The-Verscienta/kiln_cms/issues/3290))

- **Restoring a version saved before a custom field was renamed leaves that field empty.** Affects version restore and release rollback after a field rename; the old key is dropped with a log warning. Copy the value from the version compare before restoring and re-enter it afterwards.
  ([#3371](https://github.com/The-Verscienta/kiln_cms/issues/3371))

- **A site whose custom domain was saved with capital letters is unreachable on that domain.** Affects site admins on multi-site installs; requests fall back to the default site, or are refused under strict host matching, with no error at save. Enter the custom domain in lower case.
  ([#3281](https://github.com/The-Verscienta/kiln_cms/issues/3281))

- **After a site's slug or custom domain changes, published pages keep linking to the old host.** Affects bylines and other absolute URLs in fired artifacts until each document is published again. Run `mix kiln.refire_all` after the change.
  ([#3282](https://github.com/The-Verscienta/kiln_cms/issues/3282))

- **A page slugged `developers`, `sitemap.xml`, `llms.txt`, `ready` or a few other built-in names saves, but its address shows the built-in page.** Affects editors choosing those slugs; nothing warns. Pick another slug or path alias.
  ([#2898](https://github.com/The-Verscienta/kiln_cms/issues/2898))

- **A site storage profile on a region ExAws doesn't know (Backblaze B2 `us-west-004`, Wasabi `us-central-1`) fails on every upload and read; keep such sites on the instance's storage until the fix.**
  ([#3085](https://github.com/The-Verscienta/kiln_cms/issues/3085) · [long form](docs/changelog/v1.13.0.md#site-storage-unknown-region))

- **A page opened at its path alias shows no reference byline and leaves inherited (`:fallback`) fields blank, though the same page at its slug shows both; link to the slug where that matters.**
  ([#3193](https://github.com/The-Verscienta/kiln_cms/issues/3193) · [long form](docs/changelog/v1.13.0.md#alias-page-bylines-fallback))

- **A release preview shows a fragment's currently published body, not the version the same release will publish; open the target's own entry in the preview to review it.**
  ([#3289](https://github.com/The-Verscienta/kiln_cms/issues/3289) · [long form](docs/changelog/v1.13.0.md#release-preview-fragments))

- **With many Hex plugins and a hex.pm that stays slow, the same plugins at the end of the list read Unknown on every plugin check; check those on hex.pm by hand.**
  ([#3165](https://github.com/The-Verscienta/kiln_cms/issues/3165) · [long form](docs/changelog/v1.13.0.md#plugin-health-tail-packages-unknown))

- **An image in the middle of a line of Markdown disappears, alt text included, with no error.** Affects Markdown to Blocks, `body_markdown` writes and imports that go through it. Put each image on its own line.
  ([#2771](https://github.com/The-Verscienta/kiln_cms/issues/2771))

- **After `mix kiln.import.content`, body images still load from the old site.** Affects envelope imports with a media manifest: those images are never copied, and media usage doesn't track them. Keep the old site's media online, or re-upload and re-insert those images.
  ([#3326](https://github.com/The-Verscienta/kiln_cms/issues/3326))

- **A form field named `slug` stores the form's own slug instead of the visitor's answer.** Affects any form with a field whose machine name is `slug`. Rename the field (for example to `page_slug`).
  ([#3273](https://github.com/The-Verscienta/kiln_cms/issues/3273))

- **On a site with its own storage bucket, its logo and images don't show on form thank-you and error pages or on `/newsletter`.** Affects sites with a site storage profile: those pages' policy doesn't allow the bucket. No workaround short of serving those images from the instance's storage.
  ([#3266](https://github.com/The-Verscienta/kiln_cms/issues/3266))

- **A large video uploaded to a server with a slow upload link never finishes processing.** Affects instances on S3 where stripping and re-uploading the file takes over 10 minutes; every retry is killed the same way. Upload a smaller or pre-stripped file, or from a host with a faster uplink.
  ([#3337](https://github.com/The-Verscienta/kiln_cms/issues/3337))

- **`scripts/restore.sh` with a remote `RESTORE_DATABASE_URL` creates the database on the local default server, and the drill's closing `dropdb` hint points there too.** Affects operators restoring to another host. Create the target database on that server yourself first, and drop the drill database with a connection to the target server.
  ([#3329](https://github.com/The-Verscienta/kiln_cms/issues/3329))

- **An admin who publishes a draft from the content list, the bulk bar or a release isn't shown the editor's scheduled unpublish date.** Affects sites where editors may not publish; the page later comes down at that date. Open the draft in the editor to check "Scheduled unpublish at" before approving it.
  ([#2892](https://github.com/The-Verscienta/kiln_cms/issues/2892))

### Security

- **Human verification: a check that this server could not run, or whose lookup of the provider's host failed, no longer counts as the provider being down, which let sign-ins and registrations through without a check; affects 1.9.0 to 1.12.1 and 1.13.0 (GHSA-245r-j33x-hw5v).**
  They are refused instead (`503` `challenge_unavailable` on the API) unless that node's outage window was already open, and form submissions are held. Some faults on the server still count as the provider being down. See the upgrade note.
  ([GHSA-245r-j33x-hw5v](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-245r-j33x-hw5v) · [#3545](https://github.com/The-Verscienta/kiln_cms/pull/3545) · [long form](docs/changelog/v1.13.1.md#challenge-local-checks))

## [1.13.0] - 2026-11-25

Long form: [docs/changelog/v1.13.0.md](docs/changelog/v1.13.0.md) —
the 1.13.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.13.md](docs/whats-new/v1.13.md).

### Upgrade notes

- **Direct uploads: until every node runs this release, a completion handled by an older node can still lose its staged object to the cleanup job (#2724). A token whose cleanup job was never queued now answers `not_uploaded`. No migration; rolling the pin back is safe.**
  ([long form](docs/changelog/v1.13.0.md#direct-upload-claim-upgrade))
- **If you ran `mix kiln.links.backfill` on 1.5.0 to 1.12.1, run it again after upgrading: it had deleted every list reference edge, and on 1.12.1 every reference edge in a group or flexible item (#2742). Nested edges return only when each record's custom fields next change.**
  ([long form](docs/changelog/v1.13.0.md#links-backfill-multiple-upgrade))
- **A draft of a live record saved before a custom field was renamed or deleted on 1.0.0 to 1.12.1 still holds the old key: publishing it after upgrading still drops that value, so re-enter it or discard the draft (#2744). Values already lost are in version history under the old key; copy them back by hand, since a restore drops them.**
  ([long form](docs/changelog/v1.13.0.md#rename-rewrites-working-copies-upgrade))
- **On 1.9.0 to 1.12.1, saving an account's audiences panel for a waiting or rejected registration could remove audiences stored on it, even unchanged, so those registrations and accounts approved since may lack audiences you gave them (#2783). Check and re-tick them; KilnCMS can't restore them, though billing-managed audiences return on the next billing change.**
  ([long form](docs/changelog/v1.13.0.md#audiences-panel-stored-upgrade))
- **Portable Text: a record stored with a malformed body is read and delivered repaired, so a `:json` consumer can see its shape change on the next fire, and a client that sends back an artifact fired before then can get a `400` (#2768). No migration; rolling the pin back is safe.**
  A draft of such a live record pending across the upgrade can show a conflict on blocks: publish it with "Use mine", or discard it and save the draft again.
  ([long form](docs/changelog/v1.13.0.md#portable-text-write-check-upgrade))
- **Gated HTML pages now follow the reader's active membership on that site, not account-wide audiences (GHSA-4m98-m3c9-7cwx). Run `mix kiln.deprecations` to list account-wide audiences that are not on a site membership, and grant them per site.**
  ([GHSA-4m98-m3c9-7cwx](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-4m98-m3c9-7cwx) · [long form](docs/changelog/v1.13.0.md#delivery-site-membership-audiences-upgrade))

### Breaking

- **Portable Text writes: a `block_tree` body (JSON:API, GraphQL, MCP) is refused with a `400` naming the path for a few shapes that used to be stored: a `marks` entry that is an object or list; an object or list in a text block's `style`, `listItem` or `_key`, or a span's `_key`; a text block's non-numeric `level`; and a plugin `:rich_text` field holding malformed Portable Text (#2768).**
  Numbers in text slots and numeric-string levels are still coerced; a `null` mark is dropped; custom nodes' own fields are kept.
  ([long form](docs/changelog/v1.13.0.md#portable-text-write-check))

### Known issues

- **A document published again within seconds of its last publish can keep serving the earlier version.** Affects any site: a second publish or edit that lands while the first fire job is still running is dropped as a duplicate, so delivery, search and embeddings keep the older text. Until it is fixed, publish the document once more after a minute, or run `mix kiln.refire_all`.
  ([#3360](https://github.com/The-Verscienta/kiln_cms/issues/3360))

- **A duplicated text block saves empty, though the editor still shows its text.** Affects editors who duplicate a rich-text block and then type anywhere before saving. Until it is fixed, add a new text block and paste the text instead of duplicating, or re-check the copy after saving.
  ([#2778](https://github.com/The-Verscienta/kiln_cms/issues/2778))

- **In the Presentation console, an unsaved edit to a block is lost when you open another block and come back.** Affects anyone editing in the Presentation console; the next keystroke writes the saved text back over the edit. Save each block before opening the next one.
  ([#3376](https://github.com/The-Verscienta/kiln_cms/issues/3376))

- **Unsaved edits in a related-record card are lost when you trash the page or use Publish changes or the Publish confirm.** Affects reference fields with "Let editors edit the related record here"; only Save and workflow steps save the cards first. Save the cards (or press Save) before trashing or publishing.
  ([#3256](https://github.com/The-Verscienta/kiln_cms/issues/3256))

- **Video, audio and file blocks in a newsletter email link nowhere.** Affects every newsletter campaign with such blocks: the email carries relative `/media/...` links. Until it is fixed, link the file's full URL in a text block instead.
  ([#3290](https://github.com/The-Verscienta/kiln_cms/issues/3290))

- **Restoring a version saved before a custom field was renamed leaves that field empty.** Affects version restore and release rollback after a field rename; the old key is dropped with a log warning. Copy the value from the version compare before restoring and re-enter it afterwards.
  ([#3371](https://github.com/The-Verscienta/kiln_cms/issues/3371))

- **A site whose custom domain was saved with capital letters is unreachable on that domain.** Affects site admins on multi-site installs; requests fall back to the default site, or are refused under strict host matching, with no error at save. Enter the custom domain in lower case.
  ([#3281](https://github.com/The-Verscienta/kiln_cms/issues/3281))

- **After a site's slug or custom domain changes, published pages keep linking to the old host.** Affects bylines and other absolute URLs in fired artifacts until each document is published again. Run `mix kiln.refire_all` after the change.
  ([#3282](https://github.com/The-Verscienta/kiln_cms/issues/3282))

- **A page slugged `developers`, `sitemap.xml`, `llms.txt`, `ready` or a few other built-in names saves, but its address shows the built-in page.** Affects editors choosing those slugs; nothing warns. Pick another slug or path alias.
  ([#2898](https://github.com/The-Verscienta/kiln_cms/issues/2898))

- **A site storage profile on a region ExAws doesn't know (Backblaze B2 `us-west-004`, Wasabi `us-central-1`) fails on every upload and read; keep such sites on the instance's storage until the fix.**
  ([#3085](https://github.com/The-Verscienta/kiln_cms/issues/3085) · [long form](docs/changelog/v1.13.0.md#site-storage-unknown-region))

- **A page opened at its path alias shows no reference byline and leaves inherited (`:fallback`) fields blank, though the same page at its slug shows both; link to the slug where that matters.**
  ([#3193](https://github.com/The-Verscienta/kiln_cms/issues/3193) · [long form](docs/changelog/v1.13.0.md#alias-page-bylines-fallback))

- **A release preview shows a fragment's currently published body, not the version the same release will publish; open the target's own entry in the preview to review it.**
  ([#3289](https://github.com/The-Verscienta/kiln_cms/issues/3289) · [long form](docs/changelog/v1.13.0.md#release-preview-fragments))

- **With many Hex plugins and a hex.pm that stays slow, the same plugins at the end of the list read Unknown on every plugin check; check those on hex.pm by hand.**
  ([#3165](https://github.com/The-Verscienta/kiln_cms/issues/3165) · [long form](docs/changelog/v1.13.0.md#plugin-health-tail-packages-unknown))

- **An image in the middle of a line of Markdown disappears, alt text included, with no error.** Affects Markdown to Blocks, `body_markdown` writes and imports that go through it. Put each image on its own line.
  ([#2771](https://github.com/The-Verscienta/kiln_cms/issues/2771))

- **After `mix kiln.import.content`, body images still load from the old site.** Affects envelope imports with a media manifest: those images are never copied, and media usage doesn't track them. Keep the old site's media online, or re-upload and re-insert those images.
  ([#3326](https://github.com/The-Verscienta/kiln_cms/issues/3326))

- **A form field named `slug` stores the form's own slug instead of the visitor's answer.** Affects any form with a field whose machine name is `slug`. Rename the field (for example to `page_slug`).
  ([#3273](https://github.com/The-Verscienta/kiln_cms/issues/3273))

- **On a site with its own storage bucket, its logo and images don't show on form thank-you and error pages or on `/newsletter`.** Affects sites with a site storage profile: those pages' policy doesn't allow the bucket. No workaround short of serving those images from the instance's storage.
  ([#3266](https://github.com/The-Verscienta/kiln_cms/issues/3266))

- **A large video uploaded to a server with a slow upload link never finishes processing.** Affects instances on S3 where stripping and re-uploading the file takes over 10 minutes; every retry is killed the same way. Upload a smaller or pre-stripped file, or from a host with a faster uplink.
  ([#3337](https://github.com/The-Verscienta/kiln_cms/issues/3337))

- **`scripts/restore.sh` with a remote `RESTORE_DATABASE_URL` creates the database on the local default server, and the drill's closing `dropdb` hint points there too.** Affects operators restoring to another host. Create the target database on that server yourself first, and drop the drill database with a connection to the target server.
  ([#3329](https://github.com/The-Verscienta/kiln_cms/issues/3329))

- **An admin who publishes a draft from the content list, the bulk bar or a release isn't shown the editor's scheduled unpublish date.** Affects sites where editors may not publish; the page later comes down at that date. Open the draft in the editor to check "Scheduled unpublish at" before approving it.
  ([#2892](https://github.com/The-Verscienta/kiln_cms/issues/2892))

### Added

- **Conditional fields have four text tests: "contains", "does not contain", "starts with" and "ends with", ignoring case, for text, URL and choice fields ([#3270](https://github.com/The-Verscienta/kiln_cms/pull/3270)).**
  No migration.
  ([long form](docs/changelog/v1.13.0.md#condition-text-ops))

- **A flexible field can be searchable: search finds a record by its items' text (never `_id`, `_type`, `_settings`, media or reference values), and version compare and restore preview list each added, removed, changed or moved item (#2282, PR 6).**
  No migration. Flipping the flag re-fires published documents.
  ([long form](docs/changelog/v1.13.0.md#flexible-search-diff))

- **A custom field's text can go in the fired AI-readable outputs: tick "Include in AI-readable outputs" on a text, group or flexible field and its text joins the `:llm` Markdown and a `hasPart` list on the `:json_ld` node (issue 2282, last PR of the flexible-content plan). Run `mix ash.migrate`; off by default; rolling back is safe.**
  ([long form](docs/changelog/v1.13.0.md#deliver-llm))

- **An address field's editor relabels itself for the selected country ("State" and "ZIP code" for the US, "County" for the UK, "Prefecture" for Japan), hides parts the country does not use, and on a required field marks the parts the country needs. Guidance only: the API and imports are unchanged ([#2995](https://github.com/The-Verscienta/kiln_cms/issues/2995)).**
  No migration. Data: MIT-licensed commerceguys/addressing, derived from Google's CC BY 4.0 libaddressinput.
  ([long form](docs/changelog/v1.13.0.md#address-country-formats))

- **An address field offers the country's states, provinces or prefectures as a select for 62 countries and stores the area's code (`CA`, not `California`). A name or lower-case code is converted on save and unrecognized text is kept as typed ([#2996](https://github.com/The-Verscienta/kiln_cms/issues/2996)).**
  No migration. Data: MIT-licensed commerceguys/addressing, derived from Google's CC BY 4.0 libaddressinput.
  ([long form](docs/changelog/v1.13.0.md#address-admin-area-lists))

### Changed

- **A list field's errors count items one way: a value rule now says `Scores (scores) item 2 must be at most 10` (from 1) instead of `Scores (scores[1]) …`, and a type error, field conversion reports included, no longer counts a dropped repeat (#2683).**
  Only the human text changes; JSON:API `code`/`source.pointer` and GraphQL `code`/`fields` are as before. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#list-item-error-position))

### Fixed

- **The audiences panel on `/editor/accounts/(id)` shows a waiting or rejected registration's saved audiences, so saving it again no longer clears them (#2783).**
  They still grant nothing until the registration is approved. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#audiences-panel-stored))

- **Closing the content editor's image picker while an Unsplash import is still running no longer crashes the editor (#2784).**
  The photo is still added to the media library, but not to the field or block, and a flash says so.
  ([long form](docs/changelog/v1.13.0.md#picker-close-during-import))

- **A Slug field offers the Unique checkbox in `/editor/fields`, and saving a field no longer drops a constraint the form didn't post, such as a `unique` set through the API or field sync (#2780).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#fields-slug-unique))

- **A reconnect no longer replays the Fields console's Sections choices, or other forms that save as they change, over another admin's newer ones (#2782).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#auto-save-forms-no-recovery))

- **A content-list row or bulk action on a row someone else moved to trash shows a message instead of crashing the list (#2781).**
  A row action flashes and reloads the list; the bulk bar acts on the rows that remain and reports, e.g., "Publish: 3 updated, 1 no longer exists".
  ([long form](docs/changelog/v1.13.0.md#content-list-stale-row))

- **The Experiments form's goal select takes effect, so a funnel-completion experiment can be set up from `/editor/experiments` (#2779).**
  Picking a goal now shows its target picker (funnel, form or page), and typing a name no longer reloads the document list.
  ([long form](docs/changelog/v1.13.0.md#experiment-goal-select))

- **With live collaboration on, a rich-text block whose collab connection can't join now mounts a single-user editor instead of no editor at all (#2772).**
  A refused or dropped socket, a join that times out and a refused join each fall back within 15 seconds, with a notice under the block.
  ([long form](docs/changelog/v1.13.0.md#collab-join-fallback))

- **A stored rich text body in a malformed Portable Text shape (`marks` as a string, `children` that aren't spans, a `markDefs` entry that isn't an object) renders with the bad nodes repaired or skipped instead of a 500, and fires and indexes again (#2768).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#portable-text-render-guards))
- **A headless write with a malformed Portable Text body is a `400` naming the path (`block_tree[0].body[0].children[1].marks must be a list of strings (got a string)`) instead of being stored and then failing every read; a plugin `:rich_text` field gets the same check and link scrub (#2768).**
  Restore, promote, copy and import repair a stored body rather than refuse it, and a body whose top-level node isn't an object loads again.
  ([long form](docs/changelog/v1.13.0.md#portable-text-write-check-fixed))
- **The Redirects form shows a refused path as an error on its field instead of crashing the page (#2763).**
  An over-long path or locale, the root path, the target's own URL, a missing target and a write the policy refuses no longer lose the form.
  ([long form](docs/changelog/v1.13.0.md#redirects-refused-path))

- **The visual-editing preview read (`/api/visual-editing/:type/:slug`) encodes only prose: a video's `src`, a file's `download_url`, an embed's `resolved_url`, media ids and other URL or identifier fields come through unchanged, instead of with an invisible tail that made them 404 (#2770).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#visual-editing-prose-only))

- **Console fixes: Edit on a webhook, content type or social account, and Remove on a site's mail, storage, AI or search settings, no longer crash when another admin deleted the row; the newsletter's confirmed count, the overview's "All quiet." and release go-live times (now labeled UTC) are right; and a few events check more (#2764).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#console-small-defects))

- **The translations dashboard shows every variant of the slugs it lists: an older translation no longer shows as "missing" (and fails to create), and a slug whose default-locale source is older than its translations can still be exported (#2761).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#translations-slug-window))

- **A document whose parent is in the trash shows on the structure page again, at the top level and marked "Parent unavailable", and can be reordered, indented or outdented; it was invisible (#2760).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#structure-trashed-parent))
- **A newsletter campaign's counts add up: a recipient whose last delivery attempt still fails (a down MX, a hung relay) or whose campaign has no fired content is counted failed once, instead of being dropped from the tally (#2755).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#newsletter-exhausted-counts-failed))
- **An API key minted by a newer release with a scope this one doesn't know no longer breaks key lookups, the API keys page, revoke or erasure; it is refused at sign-in like a revoked key, and the security posture warns about it (#2604).**
  No migration; rolling the pin back is safe. The posture JSON's `core.api_keys` check gains the fact `unrecognized_scope_keys`.
  ([long form](docs/changelog/v1.13.0.md#api-key-unknown-scope))
- **A seat `mix kiln.beta.round` creates now records its `role_granted` in the default site's security log (raised from viewer), and an admin seat raises the platform `new_admin` alert (#2641).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#beta-round-seat-audited))
- **Over `/mcp`, `update_page` / `update_post` / `update_entry` refuse a published record, and new `save_*_working_copy` tools stage an edit to one for a person to publish, so a model's edit no longer reaches readers unreviewed (#3347).**
  No migration; rolling the pin back is safe. An MCP client that edited live records with `update_*` must switch to the working-copy tools. A project that overrides `:mcp_tools` must add the three new names. JSON:API, GraphQL and in-context editing are unchanged.
  ([long form](docs/changelog/v1.13.0.md#mcp-live-records-draft-only))
- **A large WordPress, Ghost or envelope import no longer loses its media after two minutes: each image download has its own 60-second deadline, a slow image is listed by URL, and an unresponsive host is skipped after three timeouts in a row (#2720).**
  WordPress and Ghost imports now print `media:` and `records:` progress. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#import-media-per-asset-deadline))
- **`mix kiln.changelog --check` fails on text in a bullet section that is not part of a `- ` entry, naming its line, and `--condense` refuses to run rather than delete it (#2732).**
  ([long form](docs/changelog/v1.13.0.md#changelog-stray-lines))

- **A blank, space-padded or unparseable `PORT`, `POOL_SIZE`, `SMTP_PORT` or `S3_ENDPOINT_PORT` no longer crashes boot: it keeps the default and warns like every other numeric variable (#2728).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#runtime-integer-env-vars))

- **A large direct upload no longer fails mid-completion when its staging cleanup comes due, or when the same token is completed twice at once: a completion now holds off the cleanup job until it is done (#2724).**
  `POST /api/media/uploads` answers `502 storage_failed` if that job can't be queued. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#direct-upload-cleanup-claim))

- **`mix kiln.gen.content Story --plural stories`, and `--from` a dynamic type whose URL segment isn't `<name>s`, now write `plural:` into the generated resource, so it serves at `/stories` and matches its `list_stories` interfaces instead of registering `storys` (#2731).**
  Types generated before this keep `storys` until you add `plural:` by hand. No migration.
  ([long form](docs/changelog/v1.13.0.md#gen-content-plural))

- **`mix kiln.migrations.check` judges the migration module's functions that `up`/`change` call and the SQL of `repo().query!`, and fails closed on forward code it cannot read, such as run-time SQL or a call into another module (#2736).**
  ([long form](docs/changelog/v1.13.0.md#migrations-check-follows-helpers))

- **A file over 16 MB now reaches S3 on a slow uplink: each multipart part gets time in proportion to its size instead of a fixed 30 seconds, and a part that runs out of time or meets a server error is sent again before the upload is aborted (#2725).**
  New variable `S3_UPLOAD_MIN_BYTES_PER_SECOND` (default 32768). No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#s3-part-deadline))

- **`scripts/staging.sh down` and `up` now refuse a database whose name doesn't look ephemeral (unless `KILN_STAGING_FORCE` is on) and drop or create it on the server in `STAGING_DATABASE_URL`, not libpq's default one; that variable must now be a URL naming the database in its path (#2722).**
  No migration; rolling the pin back is safe. A `down` that relied on dropping on the default server now acts on the URL's.
  ([long form](docs/changelog/v1.13.0.md#staging-script-guards-drop))

- **A webhook endpoint is no longer auto-disabled by a failure counted against a stale copy: an exhausted delivery now adds one to the failure count in the database, so a success in between resets the run, concurrent failures all count, and the "switched off" alert fires once (#2737).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#webhook-failure-atomic))
- **A second edit to a federated document is announced even when it lands while the previous `Update` is still fanning out; it was dropped as a duplicate, so followers kept the older content (#2757).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#announce-unique-executing))

- **`mix kiln.links.backfill` no longer deletes the edges of list reference fields or of references in groups and flexible items: it writes and realigns top-level single and list edges, and prints `N written, M realigned, K removed` (#2742).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#links-backfill-multiple))
- **The "Visual" button and a preview block's "Edit" link open the in-context editor on the translation you were editing; they left the locale out, so a `fr` variant's edits and autosaves landed on the `en` record sharing its slug (#2758).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#in-context-editor-locale))

- **The daily health sweep now raises a `health_overdue` or `health_expired` event for every stale record, not the same 500 per content type each day (#2738).**
  Its telemetry counts every record too. No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#health-sweep-every-record))

- **After a Save in the Presentation console, the open text block shows the saved text; it showed the text from before the save, so the next keystroke and Save wrote that old text back over the edit (#2759).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#presentation-edit-after-save))
- **Organize's tag review sets aside a run that finishes after the filter changed, instead of showing its proposals for the new selection, and a filter change no longer lets a second run start beside the first (#2762).**
  No migration; rolling the pin back is safe.
  ([long form](docs/changelog/v1.13.0.md#organize-stale-run))

- **Renaming, deleting or reshaping a custom field (group sub-fields, link fields and flexible items included) now rewrites the drafts of live records too, so *Publish changes*, a release or an unpublish no longer reports a conflict nobody made or drops the draft's value (#2744).**
  No migration. Open editors of the affected records see "changed elsewhere" once; an `If-Match` client gets one 412.
  ([long form](docs/changelog/v1.13.0.md#rename-rewrites-working-copies))

### Security

- **A deadline, a canceled or fenced backup step, or the death of its job now stops an external program (qpdf, ffmpeg/ffprobe, `pg_dump`, `pg_restore`, `tar`, `rclone`, `df`) in the official image, which has no `kill` binary, and the program's own children with it; affects 0.6.0 to 1.12.1 (GHSA-h3hm-8ff5-wr4v).**
  The kill is a process-group kill from a fixed `/bin/sh` wrapper, so it never signals a reused pid (#2624). A custom entrypoint that leaves another program as PID 1 should use an init such as `tini`.
  ([GHSA-h3hm-8ff5-wr4v](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-h3hm-8ff5-wr4v) · [#2624](https://github.com/The-Verscienta/kiln_cms/issues/2624) · [long form](docs/changelog/v1.13.0.md#external-command-group-kill))

- **Gated HTML pages, teasers and paywalls now take the reader's audiences from their active membership on that site, as the API and the read policies do; affects 0.5.0 to 1.12.1 (GHSA-4m98-m3c9-7cwx).**
  Audiences granted per site in the console now unlock HTML pages too. See the upgrade note.
  ([GHSA-4m98-m3c9-7cwx](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-4m98-m3c9-7cwx) · [long form](docs/changelog/v1.13.0.md#delivery-site-membership-audiences))

- **The content editor's Markdown mode writes a Portable Text list item at most 10 levels deep, however large its stored `level`; affects 1.0.0 to 1.12.1 (GHSA-ffw4-2w7m-xh53).**
  ([GHSA-ffw4-2w7m-xh53](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-ffw4-2w7m-xh53) · [long form](docs/changelog/v1.13.0.md#portable-text-list-level-cap))

## [1.12.2] - 2026-12-01

Long form: [docs/changelog/v1.12.2.md](docs/changelog/v1.12.2.md) —
the 1.12.2 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new in the 1.12 line, with examples and migration steps: [docs/whats-new/v1.12.md](docs/whats-new/v1.12.md).

The known issues below are carried over from 1.12.1.

### Upgrade notes

- **Human verification: before upgrading, check on every node that it can look up its provider, with `/app/bin/kiln_cms rpc 'IO.inspect(KilnCMS.Webhooks.SafeUrl.resolve_pinned("https://challenges.cloudflare.com"))'` (reCAPTCHA: `https://www.recaptcha.net`); if a node can't, sign-ins and registrations that need a check are now refused there, not let through, unless its outage window was already open, and forms are held (GHSA-245r-j33x-hw5v).**
  An IPv6 address with no usable IPv6 source address ends the same way (general OS behavior, not reproduced). Emergency: `KILN_CHALLENGE_DISABLED=1` and a restart turn human verification off. Outage windows are per node, so a rolling deploy can mix old and new behavior. No migration.
  ([GHSA-245r-j33x-hw5v](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-245r-j33x-hw5v) · [#3545](https://github.com/The-Verscienta/kiln_cms/pull/3545) · [long form](docs/changelog/v1.12.2.md#challenge-local-checks-upgrade))

### Known issues

- **With many Hex plugins and a hex.pm that stays slow, the same plugins at the end of the list read Unknown on every plugin check; check those on hex.pm by hand.**
  ([#3165](https://github.com/The-Verscienta/kiln_cms/issues/3165) · [long form](docs/changelog/v1.12.0.md#plugin-health-tail-packages-unknown))

- **A site storage profile on a region ExAws doesn't know (Backblaze B2 `us-west-004`, Wasabi `us-central-1`) fails on every upload and read; keep such sites on the instance's storage until the fix.**
  ([#3085](https://github.com/The-Verscienta/kiln_cms/issues/3085) · [long form](docs/changelog/v1.12.0.md#site-storage-unknown-region))

- **A page opened at its path alias shows no reference byline and leaves inherited (`:fallback`) fields blank, though the same page at its slug shows both; link to the slug where that matters.**
  ([#3193](https://github.com/The-Verscienta/kiln_cms/issues/3193) · [long form](docs/changelog/v1.12.0.md#alias-page-bylines-fallback))

- **A release preview shows a fragment's currently published body, not the version the same release will publish; open the target's own entry in the preview to review it.**
  ([#3289](https://github.com/The-Verscienta/kiln_cms/issues/3289) · [long form](docs/changelog/v1.12.1.md#release-preview-fragments))

### Fixed

- **An outbound request that was stopped at the wrong moment could leave its request slot taken until the node restarted.**
  The process that frees the slot now starts before the request takes one. 1.13.0 already has this fix.
  ([#3328](https://github.com/The-Verscienta/kiln_cms/pull/3328) · [long form](docs/changelog/v1.12.2.md#safe-fetch-slot-released))

### Security

- **Human verification: a check that this server could not run, or whose lookup of the provider's host failed, no longer counts as the provider being down, which let sign-ins and registrations through without a check; affects 1.9.0 to 1.12.1 and 1.13.0 (GHSA-245r-j33x-hw5v).**
  They are refused instead (`503` `challenge_unavailable` on the API) unless that node's outage window was already open, and form submissions are held. Some faults on the server still count as the provider being down. See the upgrade note.
  ([GHSA-245r-j33x-hw5v](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-245r-j33x-hw5v) · [#3545](https://github.com/The-Verscienta/kiln_cms/pull/3545) · [long form](docs/changelog/v1.12.2.md#challenge-local-checks))

## [1.12.1] - 2026-11-23

Long form: [docs/changelog/v1.12.1.md](docs/changelog/v1.12.1.md) —
the 1.12.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new in the 1.12 line, with examples and migration steps: [docs/whats-new/v1.12.md](docs/whats-new/v1.12.md).

### Upgrade notes

- **Run `mix ash.migrate` for change notes: a nullable `change_note` column on each `*_versions` table and `site_editorial_settings.change_note_types`. An overlay with its own content types runs `mix ash.codegen` for its `*_versions` tables, as for `change_severity`.**
  ([#3255](https://github.com/The-Verscienta/kiln_cms/issues/3255) · [long form](docs/changelog/v1.12.1.md#change-note-upgrade))

- **Run `mix ash.migrate`: one additive migration (`edit_inline`, a nullable boolean on `field_definitions`). Older releases never read the column, so rolling the pin back is safe.**
  ([#2283](https://github.com/The-Verscienta/kiln_cms/issues/2283) · [long form](docs/changelog/v1.12.1.md#edit-inline-option-upgrade))

- **Keyset cursors are now signed with a key derived from `SECRET_KEY_BASE`: a cursor issued before the upgrade, or by a node with a different `SECRET_KEY_BASE`, is refused with an invalid-keyset error, and the client has to start again from the first page. Nothing to configure.**
  ([#3272](https://github.com/The-Verscienta/kiln_cms/pull/3272) · [long form](docs/changelog/v1.12.1.md#keyset-signing-upgrade))

- **About 10 minutes after boot, a job deletes the section layouts no field carries, left by 1.9.x and 1.10.x (#3060), and logs each one at info. Nothing to do; `:section_layout_sweep_on_boot` turns it off. Rolling back is safe; what it deleted stays deleted.**
  ([long form](docs/changelog/v1.12.1.md#section-layout-sweep-upgrade))

- **About 10 minutes after boot, a job cancels release items left `pending` on published, rolled-back or archived releases (#3072), logging each at info. Upgrading from 1.10.x or earlier with a rolling deploy longer than that: run `KilnCMS.Release.cancel_stranded_release_items()` over `rpc` once it finishes. Rolling back is safe.**
  ([long form](docs/changelog/v1.12.1.md#stranded-release-item-sweep-upgrade))

- **Run `mix ash.migrate`: two additive migrations on `billing_webhook_events` (two nullable columns, then a partial index built `CONCURRENTLY`), and the webhook sweeper's new Oban queue, `billing_sweeper`; a hand-built `queues:` must add `billing_sweeper: 1`. Rolling back is safe ([#3159](https://github.com/The-Verscienta/kiln_cms/issues/3159)).**
  Unsettled events recorded before the upgrade, and any older than 3 days, are given up on and logged at error, not replayed.
  ([long form](docs/changelog/v1.12.1.md#billing-webhook-sweeper-upgrade))

### Known issues

- **With many Hex plugins and a hex.pm that stays slow, the same plugins at the end of the list read Unknown on every plugin check; check those on hex.pm by hand.**
  ([#3165](https://github.com/The-Verscienta/kiln_cms/issues/3165) · [long form](docs/changelog/v1.12.0.md#plugin-health-tail-packages-unknown))

- **A site storage profile on a region ExAws doesn't know (Backblaze B2 `us-west-004`, Wasabi `us-central-1`) fails on every upload and read; keep such sites on the instance's storage until the fix.**
  ([#3085](https://github.com/The-Verscienta/kiln_cms/issues/3085) · [long form](docs/changelog/v1.12.0.md#site-storage-unknown-region))

- **A page opened at its path alias shows no reference byline and leaves inherited (`:fallback`) fields blank, though the same page at its slug shows both; link to the slug where that matters.**
  ([#3193](https://github.com/The-Verscienta/kiln_cms/issues/3193) · [long form](docs/changelog/v1.12.0.md#alias-page-bylines-fallback))

- **A release preview shows a fragment's currently published body, not the version the same release will publish; open the target's own entry in the preview to review it.**
  ([#3289](https://github.com/The-Verscienta/kiln_cms/issues/3289) · [long form](docs/changelog/v1.12.1.md#release-preview-fragments))

### Added

- **A reference field can show a record card for each connected record: tick "Let editors edit the related record here" in the fields admin and each connected record the editor may change gets an "Edit the record" card ([#2283](https://github.com/The-Verscienta/kiln_cms/issues/2283)).**
  ([long form](docs/changelog/v1.12.1.md#edit-inline-option))

- **The record card now edits the record: its title and plain fields are inputs with their own Save, Discard and status chip; a published record's edits go to its working copy, and the parent's Save does not save the card ([#2283](https://github.com/The-Verscienta/kiln_cms/issues/2283)).**
  ([long form](docs/changelog/v1.12.1.md#edit-inline-card-save))

- **The editor now warns before leaving with unsaved record-card edits, the parent's Save and workflow steps save those cards first and stop at the first failure, an "Add new" record opens its card, and a row with unsaved card edits cannot be removed or replaced ([#2283](https://github.com/The-Verscienta/kiln_cms/issues/2283)).**
  ([long form](docs/changelog/v1.12.1.md#edit-inline-dirty-guard))

- **An item of a Flexible content field can hold a single image or a link to one record: pick them inside the card, saved as snapshots rebuilt from the record, masked when the reader can't see the record.**
  Re-saving such a record on the previous release fails validation; reads work.
  ([long form](docs/changelog/v1.12.1.md#flexible-media-reference))

- **A reference field can turn off the picker's "Add new": untick "Offer “Add new” in the picker" in the fields admin (stored as `"add_new": false` in the field's `selection`) and editors connect only records that already exist, from both sides of the relationship ([#3222](https://github.com/The-Verscienta/kiln_cms/issues/3222)).**
  No migration.
  ([long form](docs/changelog/v1.12.1.md#reference-add-new-off))

- **Editors can narrow a reference field's search while picking: a Type select on any field with several linked types, and Category and Tag selects where the admin ticks "Let editors narrow the search by" (stored as `"filters"` in the field's `selection`); a filter only narrows ([#3224](https://github.com/The-Verscienta/kiln_cms/issues/3224)).**
  No migration.
  ([long form](docs/changelog/v1.12.1.md#reference-picker-filters))

- **Edits can say why: a `change_note` on update, publish and Publish changes is kept on the version and shown in History; a site can make the editor ask for one per content type ("Ask why on every change" on the Safety fields page) ([#3255](https://github.com/The-Verscienta/kiln_cms/issues/3255)).**
  ([long form](docs/changelog/v1.12.1.md#change-note))

- **A reverse field can edit a connection's link fields: "Edit details" on a row opens its link values, and "Save details" saves them as an edit of the source record, as connect and disconnect already do ([#3243](https://github.com/The-Verscienta/kiln_cms/issues/3243)).**
  ([long form](docs/changelog/v1.12.1.md#reverse-link-edit))

- **A role can be granted single item types of a Flexible content field (`custom_fields.<field>.<item type>`): its editors may edit, add and remove items of that type and no others ([#2282](https://github.com/The-Verscienta/kiln_cms/issues/2282)).**
  Reordering needs the whole-field grant; the console shows a partly granted field read-only. No migration.
  ([long form](docs/changelog/v1.12.1.md#flexible-item-type-grants))

- **The reference picker shows each record's featured image as a small thumbnail in search results, picked rows and reverse-field rows ([#3265](https://github.com/The-Verscienta/kiln_cms/pull/3265)).**
  Always on; the generated `thumb` variant, a video's poster, or an original already that small, never a large original. No migration.
  ([long form](docs/changelog/v1.12.1.md#reference-picker-thumbnails))

- **A Flexible content field is now typed in the GraphQL API and in the generated clients: a `FlexibleItemValue` per item, and a `oneOf` union per field in JSON Schema, OpenAPI, TypeScript, Swift, Kotlin and `kiln-types`. `?include=field_definitions.item_types` works on type definitions.**
  Validating consumers: a flexible field's `items` was `{"type": "object"}` and is now a `$ref` to a union of closed item definitions.
  ([long form](docs/changelog/v1.12.1.md#flexible-typed-export))

### Changed

- **A form field can no longer be named `locale`, the param a submission's language is recorded from; an existing one keeps working but is flagged in the builder until renamed, and a duplicate names it `locale_2` ([#2716](https://github.com/The-Verscienta/kiln_cms/issues/2716)).**
  Admins: rename flagged fields. Body `locale` and the SDKs are unchanged. No migration.
  ([long form](docs/changelog/v1.12.1.md#form-field-locale-reserved))

- **`create_field_section` refuses a layout for a section no top-level field of its type is in, as `Invalid` on `name`: create the field first. A field sync import now writes fields before sections (#3061).**
  ([long form](docs/changelog/v1.12.1.md#field-section-create-needs-a-carrier))

### Fixed

- **With `:keyword_any` among the floor legs, a long document whose only match is a late passage is no longer dropped by the relevance floor on a large site: the floor now finds the document's own chunk however many other rows sit nearer the query (#2814, #2873).**
  Only deployments that list `:keyword_any` (or `:fuzzy`) in `SEARCH_SEMANTIC_FLOOR_LEGS` are affected. No migration.
  ([long form](docs/changelog/v1.12.1.md#floor-reads-hits-chunks-exactly))

- **A form's thank-you, not-found and refused (422) pages and the `/newsletter` sign-up and unsubscribe pages follow the visitor's light or dark theme, and with browser storage blocked the console still loads and the theme still applies, just isn't remembered (#2715, #2773).**
  ([long form](docs/changelog/v1.12.1.md#theme-script-everywhere))

- **Reordering a form's fields and duplicating a form are all-or-nothing: a refused write rolls everything back and the message names the field to fix ([#2717](https://github.com/The-Verscienta/kiln_cms/issues/2717)).**
  A legacy-invalid field (a dropdown with no options) now blocks the reorder and refuses the whole duplicate instead of being dropped from the copy.
  ([long form](docs/changelog/v1.12.1.md#form-reorder-duplicate-all-or-nothing))

- **A saved view that lost a field, locale, type or sort since it was saved is marked current, with its "no longer applies" message and its Rename / Delete bar, only when you open it, not on the plain list or a list filtered to what it has left; the field-filter builder no longer drops a second condition on one field and operator (#2785, #2741).**
  ([long form](docs/changelog/v1.12.1.md#content-list-saved-view-matching))

- **Collaborative editing (the `:collab_prototype` flag, off in production builds): prose typed after a quick rejoin now reaches the record, and a stored room state that won't decode is moved aside to a `corrupt:` row instead of failing every join to that document ([#2756](https://github.com/The-Verscienta/kiln_cms/issues/2756)).**
  ([long form](docs/changelog/v1.12.1.md#collab-writeback-corrupt-state))

- **Public pages carry a weak `ETag`, so they leave Kiln compressed and a `W/`, listed or `*` `If-None-Match` gets a `304`; a site's slug or custom-domain change moves its pages' `ETag`s and drops its cached sitemaps, feeds and `llms.txt` (#2766, #3194).**
  Every page's `ETag` changes once on upgrade: one `200` per revalidating client.
  ([long form](docs/changelog/v1.12.1.md#public-page-weak-etag))

- **Content editor: unsaved Settings on a live page survive the text autosave, and Unpublish, the other workflow buttons, Move to trash, Mark reviewed and Parent refuse until you save them instead of dropping them ([#2776](https://github.com/The-Verscienta/kiln_cms/issues/2776), [#2777](https://github.com/The-Verscienta/kiln_cms/issues/2777)).**
  ([long form](docs/changelog/v1.12.1.md#editor-unsaved-settings-kept))

- **Content editor: when a co-editor saves, an idle editor shows their save in place, and one holding unsaved text or a setting they also changed gets the conflict banner at once, so its next edit no longer overwrites theirs ([#2775](https://github.com/The-Verscienta/kiln_cms/issues/2775)).**
  ([long form](docs/changelog/v1.12.1.md#editor-peer-save-rebuild))

- **Video, audio and file blocks render their player or download link on the live page and in every preview, previews inline fragment blocks at the document's saved audience, and heading blocks render at their own level (`<h1>` to `<h6>`), all as the published page has them ([#2767](https://github.com/The-Verscienta/kiln_cms/issues/2767), [#2769](https://github.com/The-Verscienta/kiln_cms/issues/2769)).**
  ([long form](docs/changelog/v1.12.1.md#public-block-render))

- **Section layouts left without a field are deleted after boot, a layout can't be created as its section empties, and a field delete refused by its section's layout now says so instead of a generic error (#3060, #3061, #3062).**
  ([long form](docs/changelog/v1.12.1.md#section-layouts-swept))

- **Image variant and A/V probe jobs retry a failed read of the original (3 attempts, about a minute) and complete only when the store says it is gone; a variant job reads nothing for a gated item ([#3066](https://github.com/The-Verscienta/kiln_cms/issues/3066)).**
  Each failed attempt now reaches error tracking; before, a failed read from the operator's or a site's store completed the job, leaving no dimensions, variants, duration or poster.
  ([long form](docs/changelog/v1.12.1.md#media-job-read-retry))

- **Delete permanently in the media trash also removes a gated or quarantined item's private original, which stayed in private storage with no row ([#3067](https://github.com/The-Verscienta/kiln_cms/issues/3067)).**
  Orphans left by a failed delete are not swept, by design; the long form says why and how to remove one.
  ([long form](docs/changelog/v1.12.1.md#media-purge-private-original))

- **A quarantined upload purged while its metadata strip runs no longer leaves its public copy behind: the strip withdraws it, and the reaper skips an item whose strip is executing ([#3068](https://github.com/The-Verscienta/kiln_cms/issues/3068)).**
  ([long form](docs/changelog/v1.12.1.md#av-strip-purge-withdraw))

- **An empty file on S3 copies as an empty file, and a ranged request at 0 gets `416` with `Content-Range: bytes */0`; Kiln confirms the object is empty with one `HEAD` first ([#3069](https://github.com/The-Verscienta/kiln_cms/issues/3069)).**
  ([long form](docs/changelog/v1.12.1.md#s3-empty-object-range))

- **Content stuck in a release that already went live can join another release again: a boot job cancels items left `pending` on published, rolled-back or archived releases ([#3072](https://github.com/The-Verscienta/kiln_cms/issues/3072)).**
  ([long form](docs/changelog/v1.12.1.md#stranded-release-items-freed))

- **A release's item cap is exact: two adds at once at one below the cap no longer leave it one over. Adds to one release now take turns ([#3073](https://github.com/The-Verscienta/kiln_cms/issues/3073)).**
  ([long form](docs/changelog/v1.12.1.md#release-cap-exact))

- **Comping a membership the provider may still bill (`active`, `past_due` or `incomplete` with a subscription id) is refused with `Billing.Errors.StillBilled`: cancel at the provider immediately, wait for the cancellation, then comp. Fixes the 1.12.0 known issue ([#3156](https://github.com/The-Verscienta/kiln_cms/issues/3156)).**
  ([long form](docs/changelog/v1.12.1.md#comp-refused-while-billed))

- **A member rejoining after a cancellation gets a membership without the old subscription's id, period end and cancel flag, so that subscription's late events can no longer cancel or revive the new checkout; the provider customer is kept ([#3157](https://github.com/The-Verscienta/kiln_cms/issues/3157)).**
  ([long form](docs/changelog/v1.12.1.md#restart-drops-old-subscription))

- **Billing webhook events acknowledged but never processed (no job, failed after 8 attempts, stuck `processing`) are re-enqueued every 10 minutes, up to 3 times within 3 days, then given up on with an error log and `[:kiln_cms, :billing, :webhook_event, :gave_up]` ([#3159](https://github.com/The-Verscienta/kiln_cms/issues/3159)).**
  A replayed checkout no longer moves a membership's ordering stamp back.
  ([long form](docs/changelog/v1.12.1.md#billing-webhook-sweeper))

### Security

- **Ash 3.38.0: a forged keyset pagination cursor (`page[after]`/`page[before]`) could run code or inject SQL through a keyset-paginated read, without signing in (EEF-CVE-2026-124283, GHSA-m5v6-3qwf-6w9r).**
  ([#3272](https://github.com/The-Verscienta/kiln_cms/pull/3272) · [long form](docs/changelog/v1.12.1.md#ash-keyset-cursor-cve))

- **Dependency updates for advisories published during the release: `ex_aws` 2.8.1 and `ex_aws_s3` 2.6.0 (S3 key and bucket-name encoding, redirects on the instance metadata token request, XML and header injection), `db_connection` 2.10.3 (EEF-CVE-2026-133555) and `ash` 3.38.1 (EEF-CVE-2026-120299).**
  ([#3272](https://github.com/The-Verscienta/kiln_cms/pull/3272) · [long form](docs/changelog/v1.12.1.md#dependency-advisories-1-12-1))

## [1.12.0] - 2026-11-21

Long form: [docs/changelog/v1.12.0.md](docs/changelog/v1.12.0.md) —
the 1.12.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.12.md](docs/whats-new/v1.12.md).

### Upgrade notes

- **Re-scrub every staging clone made before 1.12 (`./scripts/staging.sh scrub`): older clones still hold production's S3 storage credentials and content-signing key. `staging.sh` with `KILN_BIN=mix` now runs under `MIX_ENV=prod` and needs `SECRET_KEY_BASE`, `TOKEN_SIGNING_SECRET` (and `DATABASE_SSL=false` for a local Postgres without TLS).**
  ([long form](docs/changelog/v1.12.0.md#staging-scrub-safety-upgrade))

- **Plugin field types can now hold lists: no migration, nothing to do to upgrade. Before rolling back past this release, find plugin list fields (query in docs/releasing.md, "Rolling back past plugin list fields"): older releases treat them as single values, and saving such a record there can replace the list. Don't make a plugin field a list until every node is upgraded.**
  ([#3203](https://github.com/The-Verscienta/kiln_cms/pull/3203) · [long form](docs/changelog/v1.12.0.md#plugin-list-field-types-upgrade))

- **Two S3 destinations on one bucket name now stop pruning.** If two S3 destinations name the same bucket with one prefix inside the other on different hosts, retention on both is skipped after the upgrade, with a notice on every pass, and their storage grows until you act. Give them prefixes side by side, or untick "Delete its old backups (retention)" on one of them.
  ([#3154](https://github.com/The-Verscienta/kiln_cms/pull/3154) · [long form](docs/changelog/v1.12.0.md#backup-s3-same-bucket-overlap-upgrade))

- **The destination kind `sftp` is now Kiln's own, and SFTP has its own private-host list.** A plugin destination of kind `sftp` is now answered by Kiln's adapter; delete such rows and add them again under **SFTP server**. List LAN SFTP servers in `BACKUP_SFTP_PRIVATE_HOSTS` (`BACKUP_S3_PRIVATE_HOSTS` doesn't count). Apply the `add_backup_destination_host_key` migration.
  ([#3198](https://github.com/The-Verscienta/kiln_cms/pull/3198) · [long form](docs/changelog/v1.12.0.md#backup-sftp-destination-upgrade))

- **Destination retention now deletes only this server's backups: older backups and a container's earlier ones may stop being pruned.** Backups made before v1.10.0, and those sent from a `BACKUP_DIR` that didn't survive a redeploy, are kept from now on, so storage can grow. Adopt an old backup directory on the Destinations tab, or prune those backups by hand. Apply the `destination_prune_ownership` migration.
  ([GHSA-rx2c-h7cx-wmfj](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-rx2c-h7cx-wmfj) · [#3204](https://github.com/The-Verscienta/kiln_cms/pull/3204) · [long form](docs/changelog/v1.12.0.md#backup-destination-prune-ownership-upgrade))

- **Custom asset builds and overlay Dockerfiles that don't run `mix assets.deploy`: also run `mix esbuild kiln_public --minify` before `phx.digest`. Without it signed-out pages fall back to app.js and keep working. No migration; rolling back is safe.**
  ([#3142](https://github.com/The-Verscienta/kiln_cms/pull/3142) · [long form](docs/changelog/v1.12.0.md#public-js-bundle-upgrade))

### Breaking

- **GraphQL `customWhere` `dateTime` operands are now `NaiveDateTime` and compare wall clock, as values are stored: a filter's UTC offset is dropped instead of converted, and a variable for them must be declared `NaiveDateTime` (`$t: DateTime` now fails validation; inline literals keep working) (#2678).**
  ([long form](docs/changelog/v1.12.0.md#customwhere-datetime-wall-clock))

- **`/ws/gql` reads an `authorization` connect param under `Bearer` in any case: a lowercase valid JWT connects as its user, and lowercase garbage or a bare `Bearer` is refused (`403`) instead of connecting anonymously (#2632).**
  ([#3188](https://github.com/The-Verscienta/kiln_cms/pull/3188) · [long form](docs/changelog/v1.12.0.md#ws-gql-bearer-scheme-any-case))

### Known issues

- **With many Hex plugins and a hex.pm that stays slow, the same plugins at the end of the list read Unknown on every plugin check; check those on hex.pm by hand.**
  ([#3165](https://github.com/The-Verscienta/kiln_cms/issues/3165) · [long form](docs/changelog/v1.12.0.md#plugin-health-tail-packages-unknown))

- **A site storage profile on a region ExAws doesn't know (Backblaze B2 `us-west-004`, Wasabi `us-central-1`) fails on every upload and read; keep such sites on the instance's storage until the fix.**
  ([#3085](https://github.com/The-Verscienta/kiln_cms/issues/3085) · [long form](docs/changelog/v1.12.0.md#site-storage-unknown-region))

- **Comping a member whose provider subscription is still active doesn't cancel it: the provider keeps charging, and its later events are ignored. Cancel the subscription at the provider before comping.**
  ([#3156](https://github.com/The-Verscienta/kiln_cms/issues/3156) · [long form](docs/changelog/v1.12.0.md#comp-keeps-provider-subscription))

- **A page opened at its path alias shows no reference byline and leaves inherited (`:fallback`) fields blank, though the same page at its slug shows both; link to the slug where that matters.**
  ([#3193](https://github.com/The-Verscienta/kiln_cms/issues/3193) · [long form](docs/changelog/v1.12.0.md#alias-page-bylines-fallback))

### Added

- **An embedded form can be shown in a chosen language: `data-kiln-locale` on the `embed.js` snippet (`?locale=` on `/forms/:slug/embed`); an unsupported value gets the site default and existing snippets are unchanged (#2597).**
  ([long form](docs/changelog/v1.12.0.md#embedded-form-locale))

- **A plugin field type can hold a list (`multiple?/0`, `unique_items?/0`, `kiln_plugin` 1.6), with the same editor input, write rules, API filters and schema export as core lists. A list whose type later stops taking lists is kept read-only (a "held list") instead of being dropped.**
  ([#3203](https://github.com/The-Verscienta/kiln_cms/pull/3203) · [long form](docs/changelog/v1.12.0.md#plugin-list-field-types))

- **Backups: a native SFTP destination.** Back up to any SSH server with a password or a key (Ed25519, ECDSA, RSA). A platform admin confirms the server's host key before it is used, and a changed key fails the destination and alerts platform admins. Uploads resume; retention and rescan work as for S3.
  ([#3198](https://github.com/The-Verscienta/kiln_cms/pull/3198) · [long form](docs/changelog/v1.12.0.md#backup-sftp-destination))

- **`/mcp` can read, create and update links between records: `read_content_links`, `create_content_link` and `update_content_link`, over the same payload-link actions as `/api/json/content-links`. Overlays that replace `:mcp_tools` must add them.**
  ([#3191](https://github.com/The-Verscienta/kiln_cms/pull/3191) · [long form](docs/changelog/v1.12.0.md#mcp-content-link-tools))

- **Backups → Schedule: the preview warns when a schedule would keep more than about 500 backups of each component, or more than the backup directory has room for (free space plus the backups already there); it never blocks the save.**
  ([#3172](https://github.com/The-Verscienta/kiln_cms/pull/3172) · [long form](docs/changelog/v1.12.0.md#backup-schedule-disk-warning))

- **`GET /api/site`: a site's name, X (Twitter) handle and default share image for a headless front end's link previews, public and shared-cacheable, with a CDN purge on a Branding save that changes them.**
  ([#3167](https://github.com/The-Verscienta/kiln_cms/pull/3167) · [long form](docs/changelog/v1.12.0.md#site-defaults-api))

- **`GET /api/security/plugin-health`: each installed plugin's health as JSON for monitoring, read from the server's cache and never asking hex.pm; platform administrators only, behind the host site's admin allowlist.**
  ([#3135](https://github.com/The-Verscienta/kiln_cms/pull/3135) · [long form](docs/changelog/v1.12.0.md#plugin-health-api))

### Changed

- **Analytics referrers: every figure wider than one item-day is derived from the per-day displays (a source reads `hidden` for the range if any day hid it), and only completed UTC days are shown or exported, so published figures can no longer be differenced to recover a suppressed count; low-traffic sites will see far more `hidden`, now explained on the dashboard (#2989, #2990).**
  ([long form](docs/changelog/v1.12.0.md#referrer-exact-or-hidden))

- **Search: when `query_budget` cuts a search, running sections get `cut_grace` (new, default 100 ms) to stop on their own before they are killed, so a query that finishes keeps its database connection; a cut search may answer up to that much later. New metrics `kiln_cms_search_budget_cut_returned`/`_killed`.**
  ([#3162](https://github.com/The-Verscienta/kiln_cms/pull/3162) · [long form](docs/changelog/v1.12.0.md#search-budget-cut-grace))

- **Signed-out content pages load a 2.5 KB (gzipped) `public.js` instead of the 81 KB app.js and its chunks; `mix kiln.assets.budget` keeps it free of LiveView and console code.**
  ([#3142](https://github.com/The-Verscienta/kiln_cms/pull/3142) · [long form](docs/changelog/v1.12.0.md#public-js-bundle))

- **The exhaustive referrer-suppression search (thresholds 2–20, four to six categories, totals up to 40/30/20) is now a `slow_sweep` test you can re-run; `suppress_referrer_group/2` takes an explicit category list, and published output is unchanged.**
  ([#3134](https://github.com/The-Verscienta/kiln_cms/pull/3134) · [long form](docs/changelog/v1.12.0.md#referrer-suppression-sweep))

### Fixed

- **The staging scrub removes production's S3 storage credentials (existing media still loads from production's public URLs; new uploads go to staging's own storage) and its content-signing key (staging generates its own), and `staging.sh`/`mix kiln.staging.scrub` can no longer migrate or scrub the wrong database (#2973, #2974, #2977).**
  ([long form](docs/changelog/v1.12.0.md#staging-scrub-safety))

- **Datetime custom-field filters (JSON:API, GraphQL, MCP; single, link and list fields) match stored values with fractional seconds under any spelling and compare ranges below one second; `in` takes at most 1000 values per request (#2678).**
  ([long form](docs/changelog/v1.12.0.md#custom-filter-datetime-fractions))

- **A newsletter confirmation email, its link and the confirm page are in the language the reader signed up in, and a record whose locale is no longer configured gets the site default in its `lang` and `og:locale` (#2597).**
  ([long form](docs/changelog/v1.12.0.md#locale-followups))

- **An event's recurrence rule with a date-time UNTIL now ends at that instant (a `Z` time in UTC, a floating time in the event's zone), as RFC 5545 says, instead of on its UTC date; rules saved before this release keep their old date until re-saved (#2861).**
  ([long form](docs/changelog/v1.12.0.md#recurrence-until-instant))

- **The sign-in page no longer offers "Use a passkey" on a site's own host, where the browser refuses it, and a passkey-only account on `/sign-in/verify` in a browser that can't use a passkey is told to use another browser or device, or ask an administrator (#2827, #2887).**
  ([long form](docs/changelog/v1.12.0.md#passkey-fallbacks))

- **Automation jobs now store the event payload (the document snapshot, drafts included) sealed, so a pending job's row and Oban's log lines no longer show it; jobs a 1.11 node queued still run (#2992).**
  ([long form](docs/changelog/v1.12.0.md#automation-job-payload-sealed))

- **A gallery in the carousel layout can be scrolled with the keyboard: Tab reaches it, the arrow keys scroll it, and it has a focus ring and an "Image gallery" label (#2590).**
  ([long form](docs/changelog/v1.12.0.md#gallery-carousel-keyboard))

- **A revalidating browser or CDN no longer gets a `304` for a public page whose fragments, media, translations, inherited fields, bylines, author name, category or menu links changed: the HTML `ETag` now hashes the cached payload and the menus, and type, field and locale-settings saves move every page's tag.**
  ([#3202](https://github.com/The-Verscienta/kiln_cms/pull/3202) · [long form](docs/changelog/v1.12.0.md#public-html-etag-render-inputs))

- **Federation: a publish sends one signed POST per remote inbox (a `sharedInbox` reaches all its followers) instead of one per follower, settled against every follower there; the fan-out is one transaction, so a retry no longer re-sends to inboxes already queued.**
  ([#3195](https://github.com/The-Verscienta/kiln_cms/pull/3195) · [long form](docs/changelog/v1.12.0.md#federation-shared-inbox-dedup))

- **The release refusals ("release is no longer open for changes", "release is full", and two more) are translated in the content editor (es, fr; API answers use the request's locale, from a path prefix or the configured default), and an admin's "Release a stuck claim" that wins against a running go-live or rollback now logs at info instead of error. `Releases.publish/1` and `roll_back/1` can return `{:error, :abandoned}`.**
  ([long form](docs/changelog/v1.12.0.md#release-refusal-text-abandon-log))

- **A valid `bearer`/`BEARER <jwt>` now authenticates on `/api/*`, `/gql` and `/api/feed`, reversing [1.9.0's `401`](docs/changelog/v1.9.0.md#bearer-401-hardening); `/mcp` and `POST /api/keys/rotate` take a `kiln_` key under any case or in a later `Authorization` value, and `/metrics` its token under any case (#2632).**
  ([#3188](https://github.com/The-Verscienta/kiln_cms/pull/3188) · [long form](docs/changelog/v1.12.0.md#bearer-scheme-any-case))

- **Plugin health: System, Security posture and "Check plugins now" share one check per server, so hex.pm is asked once; a check stops at 75 s and caches what it got for 15 minutes instead of being killed with nothing stored.**
  ([#3183](https://github.com/The-Verscienta/kiln_cms/pull/3183) · [long form](docs/changelog/v1.12.0.md#plugin-check-single-flight))

- **Accepting an invitation to the default site at a lower tier no longer demotes an account with no membership but a legacy editor or admin role: its tier is carried into a membership first and the accept reports it already a member. An admin's own Add is unchanged.**
  ([#2574](https://github.com/The-Verscienta/kiln_cms/issues/2574) · [long form](docs/changelog/v1.12.0.md#invitation-keeps-legacy-tier))

- **Billing webhooks: an event older than the last one applied, about a different subscription than the membership holds, or for a `comped` membership is now ignored (with the reason stored on its `billing_webhook_events` row) instead of overwriting it; new nullable column `last_provider_event_at`, rollback-safe.**
  ([#2749](https://github.com/The-Verscienta/kiln_cms/issues/2749) · [long form](docs/changelog/v1.12.0.md#webhook-ordering-identity))

- **Backups History: on a host where both cron and the app back up, an imported row no longer reads "probably expired" just because the app wrote the latest manifest; it reads "expired" only when a later cron prune, by its own keep days, would have removed it.**
  ([#3161](https://github.com/The-Verscienta/kiln_cms/pull/3161) · [long form](docs/changelog/v1.12.0.md#backup-history-cron-keep-days))

- **Members of a non-default site: the content list's New buttons and the translations dashboard's Missing chips and actions now follow that site's content-type scope, not the default site's (display only; the policies were already correct). `Scoping.permitted?/4` and `explicitly_permits?/4` accept a bare org id and raise `ArgumentError` on shapes that name no org.**
  ([#2599](https://github.com/The-Verscienta/kiln_cms/issues/2599) · [long form](docs/changelog/v1.12.0.md#scoping-bare-org-id))

- **Billing webhooks: recording an event and enqueueing its job are now one transaction, so a failure leaves nothing recorded and the provider's retry starts clean; redelivering an unfinished event re-enqueues it, and a worker that crashes or stalls is retried or reclaimed after 10 minutes.**
  ([#2748](https://github.com/The-Verscienta/kiln_cms/issues/2748) · [long form](docs/changelog/v1.12.0.md#billing-webhook-lost-events))

- **Backups: two S3 destinations that name one bucket through different hosts (AWS global vs regional, R2 jurisdiction hosts, a MinIO by name and by IP) no longer both prune it; neither does, and the Destinations badge says why.**
  ([#3154](https://github.com/The-Verscienta/kiln_cms/pull/3154) · [long form](docs/changelog/v1.12.0.md#backup-s3-same-bucket-overlap))

- **Billing webhooks: a database fault while resolving an event's membership now fails the event and Oban retries it (8 attempts) instead of dropping it as `ignored`; a metadata mismatch halts the lookup as `ignored` (`metadata_mismatch`) with nothing written.**
  ([#2754](https://github.com/The-Verscienta/kiln_cms/issues/2754) · [long form](docs/changelog/v1.12.0.md#webhook-resolve-ladder-errors))

- **Choosing "join" again on a tier you already hold no longer demotes an `active`, `past_due` or `comped` membership to `incomplete`; the member is sent to `/account` with a notice instead, and no second checkout is opened.**
  ([#2747](https://github.com/The-Verscienta/kiln_cms/issues/2747) · [long form](docs/changelog/v1.12.0.md#billing-recheckout-keeps-live-membership))

- **Experiments: a second Start, Conclude or Archive from a stale page or struct is refused instead of overwriting the first (the console reloads with a notice; `mix kiln.experiment conclude` reports the error instead of crashing), and a test now fails when any state machine transition lacks a from-state filter.**
  ([#3133](https://github.com/The-Verscienta/kiln_cms/pull/3133) · [long form](docs/changelog/v1.12.0.md#experiment-transition-compare-and-swap))

- **Backups: `BACKUP_RCLONE_REMOTE_PRUNE=true` lets in-app backups prune the env remote (only what this backup directory's in-app runs sent there); each retention list/delete call gets its own time limit; the Destinations "Prunes" badge shows only when pruning can run.**
  ([#3119](https://github.com/The-Verscienta/kiln_cms/pull/3119) · [long form](docs/changelog/v1.12.0.md#backup-destination-retention-gaps))

- **idna 8.0.0 fixes EEF-CVE-2026-117678: a long `xn--` label in an email address's domain no longer costs super-linear CPU when Swoosh encodes it to send mail.**
  ([#3121](https://github.com/The-Verscienta/kiln_cms/pull/3121) · [long form](docs/changelog/v1.12.0.md#idna-punycode-length-advisory))

- **A host `backup.sh prune` that skips or can't finish now shows on the Backups page and Home (it writes `.kiln-prune-status.json`), and the app no longer deletes a local backup whose stale hold marker it couldn't remove.**
  ([#3117](https://github.com/The-Verscienta/kiln_cms/pull/3117) · [long form](docs/changelog/v1.12.0.md#backup-local-retention-gaps))

- **A hung backup directory no longer stops a node's heartbeat while it records another node's interrupted backup; a restarted node keeps its last directory id for 180 s; a resume waiting on a backup record that can't be read says so; and a heartbeat restart no longer leaves its own paused queue paused.**
  ([#3116](https://github.com/The-Verscienta/kiln_cms/pull/3116) · [long form](docs/changelog/v1.12.0.md#backup-heartbeat-lock-gaps))

- **Backups History: the "couldn't check" chips explain themselves, a media set whose missing parts were copied off-site says which ones, and Home's red backup strip shows the schedule and cron lines only when a backup is actually overdue.**
  ([#3114](https://github.com/The-Verscienta/kiln_cms/pull/3114) · [long form](docs/changelog/v1.12.0.md#backup-history-home-polish))

- **Backups → Schedule: a warning when `KILN_BACKUP_SCHEDULER_CRON` ticks less often than a schedule runs; the tab no longer freezes on a hung backup directory; and a keep-days change made while a backup runs reaches the `.hold` markers when it ends, even if it failed.**
  ([#3112](https://github.com/The-Verscienta/kiln_cms/pull/3112) · [long form](docs/changelog/v1.12.0.md#backup-schedule-tab-followups))

### Security

- **phoenix 1.8.17 fixes EEF-CVE-2026-128361 (a non-string Presence key crashes the tracker) and EEF-CVE-2026-129344 (a client on the V1 serializer crashes binary broadcasts); Kiln was not exposed: its Presence keys are server-made strings and it broadcasts no binary payloads.**
  ([#3205](https://github.com/The-Verscienta/kiln_cms/pull/3205) · [long form](docs/changelog/v1.12.0.md#phoenix-presence-serializer-advisories))

- **A database restored on another server no longer prunes the original server's backups on its destinations: retention deletes only what this server's backup directory sent, plus directories a platform admin adopts (GHSA-rx2c-h7cx-wmfj).**
  ([GHSA-rx2c-h7cx-wmfj](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-rx2c-h7cx-wmfj) · [#3204](https://github.com/The-Verscienta/kiln_cms/pull/3204) · [long form](docs/changelog/v1.12.0.md#backup-destination-prune-ownership))

- **phoenix_live_view 1.2.14 fixes EEF-CVE-2026-126334 (a LiveView joined without `"url"` skipped its `live_session` `on_mount` hooks); Kiln was not exposed, because `KilnCMSWeb.LiveRouteGuard` already refused those joins (#688).**
  ([#3190](https://github.com/The-Verscienta/kiln_cms/issues/3190) · [long form](docs/changelog/v1.12.0.md#liveview-url-less-join))

## [1.11.0] - 2026-11-18

Long form: [docs/changelog/v1.11.0.md](docs/changelog/v1.11.0.md) —
the 1.11.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.11.md](docs/whats-new/v1.11.md).

### Upgrade notes

- **Overlays and plugins: the field type names `address` and `flexible` are now built in. Rename a type that uses either.**
  ([long form](docs/changelog/v1.11.0.md#address-field-type-name-upgrade))

- **Run `mix ash.migrate` (new nullable `field_definitions.flex_of_id` and `item_setting`, part of #2282). Nothing changes for existing fields; rolling back is safe.**
  ([#2969](https://github.com/The-Verscienta/kiln_cms/pull/2969) · [long form](docs/changelog/v1.11.0.md#flexible-item-types-upgrade))

- **Run `mix ash.migrate` (new table `backup_destinations`, new `backup_runs.destinations` and `offsite_status`). Don't start a backup until every node runs this release. After rolling back to 1.10, backups sent to a stored destination read wrong in History: 1.10 refuses their Run writes.**
  ([long form](docs/changelog/v1.11.0.md#backup-destinations-upgrade))

- **Run `mix ash.migrate` (new table `backup_notices`, for the backup warnings under Added). Nothing to backfill; rolling back is safe.**
  ([long form](docs/changelog/v1.11.0.md#backup-notices-upgrade))

- **Run `mix ash.migrate` (new table `backup_uploads`, for resumable backup uploads; part of #2223). No environment variable to set; rolling back is safe.**
  ([#3081](https://github.com/The-Verscienta/kiln_cms/pull/3081) · [long form](docs/changelog/v1.11.0.md#resumable-backup-uploads-upgrade))

- **About 10 minutes after boot, a job deletes the newsletter subscriptions still linked to accounts erased before this release (`:erasure_backfill_on_boot`, default on). No migration; rolling back is safe, and what it deleted stays deleted.**
  ([#2991](https://github.com/The-Verscienta/kiln_cms/issues/2991) · [long form](docs/changelog/v1.11.0.md#erasure-backfill-newsletter-upgrade))

- **The boot-time erasure backfill now also demotes the site memberships of accounts erased before this release (its result gains `memberships`). No migration; rolling back is safe.**
  ([#2774](https://github.com/The-Verscienta/kiln_cms/issues/2774) · [long form](docs/changelog/v1.11.0.md#erasure-backfill-memberships-upgrade))

- **About 10 minutes after boot and daily, a job drops form submission data and automation payloads from finished jobs (`KILN_PRIVATE_ARGS_SCRUB_CRON`). No migration. Drain the `mail` queue before rolling back: form mail queued by this release fails on the previous one and is lost.**
  ([#2992](https://github.com/The-Verscienta/kiln_cms/issues/2992) · [long form](docs/changelog/v1.11.0.md#private-job-args-upgrade))

- **In-app backups name their temporary files `<name>.<job>-<attempt>.partial`. No migration; update the host's `scripts/backup.sh` in the same rollout, since an older copy doesn't recognize the new names. Rolling back is safe.**
  ([long form](docs/changelog/v1.11.0.md#backup-step-files-fenced-upgrade))

- **Workflow and task mail jobs now carry ids (no migration). Drain the `mail` queue before rolling back: those queued by this release fail eight times on the previous one and are discarded. Upgrading straight from 1.9.x, old-shape mail still waiting is not sent.**
  ([#3019](https://github.com/The-Verscienta/kiln_cms/issues/3019) · [long form](docs/changelog/v1.11.0.md#workflow-task-mail-ids-upgrade))

- **Account mail jobs now record the account they are for. No migration, nothing to drain. During a rolling deploy old nodes send without the new check; rolling back is safe.**
  ([long form](docs/changelog/v1.11.0.md#account-mail-names-account-upgrade))

- **The boot-time erasure backfill now also clears what accounts erased before #2514 kept: audiences, push subscriptions, private saved views and notifications (its result gains those four keys). No migration; rolling back is safe.**
  ([long form](docs/changelog/v1.11.0.md#erasure-backfill-2514-steps-upgrade))

- **In-app backups and demo resets now require TLS when the app does, refuse a `key=value` database URL with a password, and give up after `BACKUP_LOCK_WAIT_SECONDS` (600 s) on a table lock; `?ssl=false` becomes `sslmode=disable`. Cron: put `sslmode` in `DATABASE_URL`. No migration; rolling back is safe.**
  ([long form](docs/changelog/v1.11.0.md#backup-pg-tools-connection-upgrade))

- **Copy the new `scripts/backup.sh` and `scripts/restore.sh` to every host. `RESTORE_REQUIRE_CHECKSUM=1` now also makes `restore.sh db` and `drill` refuse a dump with no `kiln-db-<stamp>.sha256` (an old one, or a renamed one). No migration; rolling back is safe.**
  ([long form](docs/changelog/v1.11.0.md#backup-script-hardening-upgrade))

- **Run `mix ash.migrate` (new `users.notify_on_webhook_failure`, default `true`). Rolling back is safe; 1.10 shows the new webhook notices as a neutral line.**
  ([long form](docs/changelog/v1.11.0.md#webhook-failure-alerts-upgrade))

- **Run `mix ash.migrate` (new nullable `backup_node_beats.last_dir_id`). Until every node runs this release, a node on the previous one still resumes a backup from a copy of its files while the source host is alive. Rolling back is safe.**
  ([#3090](https://github.com/The-Verscienta/kiln_cms/pull/3090) · [long form](docs/changelog/v1.11.0.md#backup-resume-source-host-first-upgrade))

- **Run `mix ash.migrate` (new nullable `backup_node_beats.dir_queue` and `dir_queue_boot_id`). Finish a rolling deploy before you start, cancel or resume a backup. Before rolling back past this release, cancel running backups or let them finish.**
  ([#3094](https://github.com/The-Verscienta/kiln_cms/pull/3094) · [long form](docs/changelog/v1.11.0.md#backup-dir-queues-upgrade))

- **Re-send (#2949) adds a backup-lock step, `resend`: finish a rolling deploy before you click Re-send, and cancel a running re-send before you roll back.**
  ([#3105](https://github.com/The-Verscienta/kiln_cms/pull/3105) · [long form](docs/changelog/v1.11.0.md#backup-resend-upgrade))

- **An in-app media backup that skipped a folder it could list but not enter (for example mode 0644) now fails, naming the folder, as cron already did. Fix the folder's permissions or add it to `BACKUP_MEDIA_EXCLUDE`. Cron now also resets an existing `$BACKUP_DIR/media` to 0700 on every run and fails if it can't.**
  ([#3096](https://github.com/The-Verscienta/kiln_cms/pull/3096) · [long form](docs/changelog/v1.11.0.md#backup-cron-app-parity-upgrade))

- **Backups now check free space before the database dump and before the media parts, and refuse at once when the disk is short (cron too). The new `BACKUP_FREE_SPACE_CHECK=false` turns the check off, for example when media compresses well and the estimate is too high.**
  ([#3097](https://github.com/The-Verscienta/kiln_cms/pull/3097) · [long form](docs/changelog/v1.11.0.md#backup-free-space-preflight-upgrade))

- **A backup, restore, staging or demo database URL with `sslpassword` in its query is now refused before pg_dump, pg_restore or psql runs. Decrypt the client key (`openssl pkey -in client.key -out client.key.plain`), `chmod 0600` it, point `sslkey=` at it and drop `sslpassword`.**
  ([#3099](https://github.com/The-Verscienta/kiln_cms/pull/3099) · [long form](docs/changelog/v1.11.0.md#backup-url-sslpassword-upgrade))

- **A field-sync file exported by this release doesn't import into 1.10.x (every field carries `step`/`prefix`/`suffix`, every type `title_template`): upgrade environments together, or strip those keys first.**
  ([long form](docs/changelog/v1.11.0.md#field-sync-export-not-importable-by-1-10))

### Breaking

- **`KilnCMS.Staging.scrub!/1` over `rpc` now refuses a node whose Oban runs jobs: scrub a new clone before serving (`mix kiln.staging.scrub` or `Release.scrub_staging/0`); `allow_live?: true` re-scrubs a scrubbed clone and pauses every queue until restart.**
  ([long form](docs/changelog/v1.11.0.md#staging-scrub-refuses-live-node))

- **`mix kiln.staging.scrub` and `Release.scrub_staging/0` now refuse, changing nothing, while an overlay or plugin domain owns a non-content table with no `staging_scrub/0` entry: add `{:purge, R}`, `{:rewrite, R, set: [...]}` or `{:keep, R, "reason"}` for each and require `{:kiln_plugin, "~> 1.5"}`.**
  ([long form](docs/changelog/v1.11.0.md#plugin-staging-scrub-refuses-undeclared))

- **Field sync import refuses a non-default `"sections"` entry no field carries (a hand-edited file that imported before now fails, nothing written). An entry at the default deletes the stored layout, and a section the import empties loses its layout, without `--prune`.**
  ([long form](docs/changelog/v1.11.0.md#field-sync-section-entries-stricter))

- **Calling `:publish_scheduled`, `:unpublish_scheduled` or `:archive_scheduled` directly (`CMS.publish_scheduled_page!` and the like) on a record whose date hasn't passed now returns a `StaleRecord` and changes nothing: make the date due first, or call `:publish`, `:unpublish` or `:archive`.**
  ([long form](docs/changelog/v1.11.0.md#scheduled-content-actions-due-only))

### Known issues

- **Two referrer breakdowns of overlapping traffic (dashboard span vs. the export's days, site chart vs. item bars, 7 vs. 30 days, today read twice) can be differenced to recover a suppressed count. No workaround short of turning off `KILN_ANALYTICS_REFERRERS`.**
  ([#2989](https://github.com/The-Verscienta/kiln_cms/issues/2989) · [long form](docs/changelog/v1.11.0.md#referrer-breakdowns-differenced))

- **Automation jobs still hold the event's document, drafts included, in plain text while pending and in Oban's `job:start` / `job:stop` log lines, until the next release seals it. No workaround short of logging above `info`.**
  ([#2992](https://github.com/The-Verscienta/kiln_cms/issues/2992) · [long form](docs/changelog/v1.11.0.md#automation-payload-plain-in-pending-jobs))

- **GraphQL `customWhere` with `dateTime` can miss date-time list items saved with fractional seconds.**
  ([#2678](https://github.com/The-Verscienta/kiln_cms/issues/2678) · [long form](docs/changelog/v1.11.0.md#graphql-customwhere-datetime-fractional-seconds))

- **On a site other than the default one, New draft and Translations can be offered or hidden by the default site's type scope.**
  ([#2599](https://github.com/The-Verscienta/kiln_cms/issues/2599) · [long form](docs/changelog/v1.11.0.md#non-default-site-new-draft-type-scope))

- **Lock and teaser pages, embedded forms and newsletter confirmation mail can be in the wrong language on a multilingual site.**
  ([#2597](https://github.com/The-Verscienta/kiln_cms/issues/2597) · [long form](docs/changelog/v1.11.0.md#locale-lock-teaser-embed-newsletter))

- **A gallery carousel can't be scrolled with the keyboard.**
  ([#2590](https://github.com/The-Verscienta/kiln_cms/issues/2590) · [long form](docs/changelog/v1.11.0.md#gallery-carousel-keyboard))

- **The sign-in page on a site's own address offers "Use a passkey", which fails there.**
  ([#2827](https://github.com/The-Verscienta/kiln_cms/issues/2827) · [long form](docs/changelog/v1.11.0.md#site-host-offers-passkey))

- **"Confirm it's you with your passkey" shows no passkey button.**
  ([#2887](https://github.com/The-Verscienta/kiln_cms/issues/2887) · [long form](docs/changelog/v1.11.0.md#confirm-passkey-no-button))

- **A recurrence rule with a date-time `UNTIL` (`…T000000Z`) can end a day early or late.**
  ([#2861](https://github.com/The-Verscienta/kiln_cms/issues/2861) · [long form](docs/changelog/v1.11.0.md#recurrence-until-date-time))

- **A member who starts checkout again for the tier they hold drops to "incomplete" and loses access.**
  ([#2747](https://github.com/The-Verscienta/kiln_cms/issues/2747) · [long form](docs/changelog/v1.11.0.md#re-checkout-drops-to-incomplete))

- **A scrubbed staging clone keeps production's S3 storage credentials.**
  ([#2973](https://github.com/The-Verscienta/kiln_cms/issues/2973) · [long form](docs/changelog/v1.11.0.md#staging-scrub-keeps-storage-credentials))

- **A scrubbed staging clone keeps the provenance signing key.**
  ([#2974](https://github.com/The-Verscienta/kiln_cms/issues/2974) · [long form](docs/changelog/v1.11.0.md#staging-scrub-keeps-provenance-key))

- **`scripts/staging.sh up` with the default `KILN_BIN=mix` migrates the dev database unless `MIX_ENV=prod` is set.**
  ([#2977](https://github.com/The-Verscienta/kiln_cms/issues/2977) · [long form](docs/changelog/v1.11.0.md#staging-sh-mix-migrates-dev-db))

### Added

- **Backups → History: a partly off-site backup (or one not copied off-site) whose files are still on disk gets a Re-send button that sends it to the destinations it missed, re-checking every file first; the run's status never changes.**
  ([#3105](https://github.com/The-Verscienta/kiln_cms/pull/3105) · [long form](docs/changelog/v1.11.0.md#backup-resend))

- **Site admins are told when a webhook stops getting through: a bell notice and an email on the first delivery that exhausts its retries, and again when the endpoint is auto-disabled. The email can be turned off under Your settings.**
  ([#3056](https://github.com/The-Verscienta/kiln_cms/issues/3056) · [long form](docs/changelog/v1.11.0.md#webhook-failure-alerts))

- **A new custom field type, Flexible content: an ordered list of items of different kinds (a hero, a quote), defined under Fields (Item types panel) and edited as cards in the content editor. Field-sync files now carry `item_types`, which 1.10 refuses.**
  ([long form](docs/changelog/v1.11.0.md#flexible-content))

- **A built-in `:address` custom field type: a postal address stored as one object, with a country select, trimmed single-line parts and a postal-code format check for 14 countries.**
  Served as generic JSON, filterable only for "Empty or not", not sortable. Country-driven labels, region lists and schema.org output are not yet.
  ([#2279](https://github.com/The-Verscienta/kiln_cms/issues/2279) · [long form](docs/changelog/v1.11.0.md#address-field-type))

- **Number fields: Step, Prefix and Suffix in the Validation fieldset and a Slider editor input. Field-sync exports now carry `step`, `prefix` and `suffix`, which a release before this one refuses as unknown keys.**
  ([#2966](https://github.com/The-Verscienta/kiln_cms/issues/2966) · [long form](docs/changelog/v1.11.0.md#number-field-options))

- **GraphQL `customWhere` takes `_or` / `_and` / `_not` groups, the typed form of `customFilter`'s: same nesting (4 deep), same member cap (50), same errors for unknown and private fields.**
  ([#2445](https://github.com/The-Verscienta/kiln_cms/issues/2445) · [long form](docs/changelog/v1.11.0.md#graphql-custom-where-groups))

- **Import field definitions from the console: upload a file, review the dry-run diff and data-loss refusals, confirm `--prune` and `--allow-data-loss` separately, and apply.** ([#2438](https://github.com/The-Verscienta/kiln_cms/issues/2438) · [long form](docs/changelog/v1.11.0.md#field-sync-screen))

- **Backups → Destinations: send in-app backups to several places (a directory on the server, a named rclone remote, a plugin's), each tested and pruned of only what this installation sent. A backup that reaches only some succeeds as "Partly off-site" and raises the alarm.**
  ([#2220](https://github.com/The-Verscienta/kiln_cms/issues/2220) · [long form](docs/changelog/v1.11.0.md#backup-destinations))

- **`kiln_plugin` 1.5.0: plugins can add backup destinations (`Kiln.BackupDestination`, `c:Kiln.Plugin.backup_destinations/0`).**
  ([#2220](https://github.com/The-Verscienta/kiln_cms/issues/2220) · [long form](docs/changelog/v1.11.0.md#backup-destination-plugins))

- **Backup uploads can resume: a destination adapter that opts in continues a cut-off upload on the next attempt. Every `put/3` gets `opts[:deadline]` and may answer `{:ok, :already_present}` or a permanent error, which fails that destination at once.**
  ([#3081](https://github.com/The-Verscienta/kiln_cms/pull/3081) · [long form](docs/changelog/v1.11.0.md#resumable-backup-uploads))

- **Backups → Destinations: a new kind, S3-compatible storage (AWS S3, R2, B2, Wasabi, MinIO, Garage), with resumable multipart uploads, a Test, and retention. A store on a private network or over `http://` needs its host in the new `BACKUP_S3_PRIVATE_HOSTS`.**
  ([#3086](https://github.com/The-Verscienta/kiln_cms/pull/3086) · [long form](docs/changelog/v1.11.0.md#s3-backup-destination))

- **`kiln_plugin` 1.5.0: plugins declare what the staging scrub does to each table their domains own (`c:Kiln.Plugin.staging_scrub/0`): purge, rewrite columns, or keep with a reason, all checked before the scrub changes anything.**
  ([#2975](https://github.com/The-Verscienta/kiln_cms/issues/2975) · [long form](docs/changelog/v1.11.0.md#plugin-staging-scrub))

- **Backup schedules can run every 2, 4, 8 or 12 hours. A schedule that runs more often than daily must set Keep for (days), and its alarm threshold drops to 8 to 18 hours.**
  ([#2219](https://github.com/The-Verscienta/kiln_cms/issues/2219) · [long form](docs/changelog/v1.11.0.md#backup-sub-daily-schedules))

- **Backups → History badges each backup a schedule's keep settings hold: "Kept by a schedule: Database" or "… Media".**
  ([#2933](https://github.com/The-Verscienta/kiln_cms/issues/2933) · [long form](docs/changelog/v1.11.0.md#backup-history-held-badge))

- **Retention skipped or stopped part-way, locally or on a destination, now shows on the Backups page and turns Home's backup strip red until a clean pass clears it. Four backup metrics are registered.**
  ([long form](docs/changelog/v1.11.0.md#backup-retention-warnings))

- **The Backups page and the Schedule tab warn for eight days when a backup a schedule keeps was deleted outside the app, usually by a host `backup.sh` older than the hold markers.**
  ([long form](docs/changelog/v1.11.0.md#backup-held-deleted-warning))

- **Color fields can be limited to a palette (`validation["palette"]`, shown as swatches in the editor) and JSON fields can carry a JSON Schema (`validation["json_schema"]`, draft 2020-12, local `$ref` only, bounded, never fetches); both are checked when a value changes. No migration.**
  ([#2962](https://github.com/The-Verscienta/kiln_cms/issues/2962) · [long form](docs/changelog/v1.11.0.md#color-palette-json-schema))

- **A content type can build every record's title from its fields with a title template (`{{ field.last_name }}, {{ field.first_name }}`): editors no longer type one, and existing titles are re-derived.**
  ([#2968](https://github.com/The-Verscienta/kiln_cms/issues/2968) · [long form](docs/changelog/v1.11.0.md#computed-titles))

### Changed

- **A document whose `:user` custom field names an erased person is refused on its next save that changes custom fields ("must be a person on this site"), as for a removed member.**
  ([#2774](https://github.com/The-Verscienta/kiln_cms/issues/2774) · [long form](docs/changelog/v1.11.0.md#user-field-erased-person))

- **`custom_sort` / `customSort` now sorts a single-valued reference or media field by its target's current title (filename), last where the caller cannot read the target; a list of them is still refused.**
  ([#2444](https://github.com/The-Verscienta/kiln_cms/issues/2444) · [long form](docs/changelog/v1.11.0.md#sort-reference-media))

- **The content list can sort by a single-valued reference or media field too (Sort by → Field), by the target's current title or filename.**
  ([#2444](https://github.com/The-Verscienta/kiln_cms/issues/2444) · [long form](docs/changelog/v1.11.0.md#list-sort-reference-media))

- **Telemetry: `[:kiln_cms, :backups, :retention, :skipped | :stopped]` now also fire for destinations (`scope: :destination`); local events carry `scope: :local`. Match on `scope` to count local only.**
  ([long form](docs/changelog/v1.11.0.md#backup-retention-telemetry-scope))

- **Contributors: the backup script tests also run in CI under bash 3.2.57 and under bsdtar, and check that busybox tar is refused. The docs now say `backup.sh all` keeps its verified database dump when it refuses a tar.**
  ([long form](docs/changelog/v1.11.0.md#backup-scripts-portability-ci))

- **Form mail built from the stored submission when the job runs: a submission deleted or marked spam before then sends nothing, and no confirmation goes out if its email field was removed or renamed, or the autoresponder switched off, since.**
  ([#2992](https://github.com/The-Verscienta/kiln_cms/issues/2992) · [long form](docs/changelog/v1.11.0.md#form-mail-reads-stored-submission))

- **Workflow and task mail checks again when it sends: an event muted since it was queued is not sent, nor is mail about content trashed or deleted, a comment deleted, or a task completed, deleted or reassigned in the meantime.**
  ([#3019](https://github.com/The-Verscienta/kiln_cms/issues/3019) · [long form](docs/changelog/v1.11.0.md#workflow-task-mail-send-time-checks))

- **Workflow and task mail is not sent to an address on the instance suppression list or the site's own, checked when it sends; a list that can't be read retries the job.**
  ([#3036](https://github.com/The-Verscienta/kiln_cms/issues/3036) · [long form](docs/changelog/v1.11.0.md#workflow-task-mail-suppression))

- **The "Someone tried to create a (site) account with your address" notice is not sent if no account holds the address by the time it is queued.**
  ([#3035](https://github.com/The-Verscienta/kiln_cms/issues/3035) · [long form](docs/changelog/v1.11.0.md#registration-notice-needs-account))

- **The API key reuse email names the key's owner by display name, or "account" and their id, instead of their email address.**
  ([#3035](https://github.com/The-Verscienta/kiln_cms/issues/3035) · [long form](docs/changelog/v1.11.0.md#api-key-reuse-alert-names-owner))

- **`backup.sh` stops at once on `HUP`, `INT` or `TERM`: it stops the running `pg_dump`, `tar` or `rclone` (`TERM`, then `KILL` after 5 s) and cleans up, instead of waiting for it to finish; a second signal no longer cuts the cleanup short.**
  ([long form](docs/changelog/v1.11.0.md#backup-sh-signals-stop-child))

- **The email telling someone a platform admin removed their passkey or authenticator app names that admin by display name ("an administrator" when they have none) instead of their email address.**
  ([#3044](https://github.com/The-Verscienta/kiln_cms/issues/3044) · [long form](docs/changelog/v1.11.0.md#factor-removed-notice-names-admin))

- **Backup steps and marker syncs that must run where a backup directory is now go to that directory's own Oban queue, `backup_dir_<id>`, so they no longer use up attempts on nodes without the files. One left there with no server for its directory fails the backup after 30 minutes.**
  ([#3094](https://github.com/The-Verscienta/kiln_cms/pull/3094) · [long form](docs/changelog/v1.11.0.md#backup-dir-queues))

### Fixed

- **The `kiln_reporting_v1` views show a reference inside a group row or a
  flexible item as `{id, type}` only, never the target's title or slug.**
  ([#2282](https://github.com/The-Verscienta/kiln_cms/issues/2282) · [long form](docs/changelog/v1.11.0.md#the-kilnreportingv1-views-show-a-reference-inside-a-group-row-or-a-flexible))

- **`scripts/staging.sh up` stops when `pg_dump` or `psql` fails, under bash 3.2 on Linux too; it used to migrate and scrub an empty clone.**
  ([#3020](https://github.com/The-Verscienta/kiln_cms/pull/3020) · [long form](docs/changelog/v1.11.0.md#staging-up-stops-on-a-failed-copy))

- **The staging scrub now removes newsletter subscribers, form submissions, suppression lists, federation followers and keys, per-site integrations and every queued job, and no cloned job can run first. Re-scrub any clone you share.**
  ([#2721](https://github.com/The-Verscienta/kiln_cms/issues/2721) · [long form](docs/changelog/v1.11.0.md#staging-scrub-personal-data))

- **A section's layout is deleted with its last field by every route (rename, cleared section, delete, join graduation, sync), so a later field no longer inherits it; a section rename in the fields admin decides from the fields as they are at Save.**
  ([#2652](https://github.com/The-Verscienta/kiln_cms/issues/2652) · [long form](docs/changelog/v1.11.0.md#section-layouts-kept-in-step))

- **`/embed.js` mounts nothing when `data-kiln-origin` isn't an `http:` or `https:` URL, and it and `@kiln-cms/client` trim trailing slashes without a quadratic regex.**
  ([#2947](https://github.com/The-Verscienta/kiln_cms/pull/2947) · [long form](docs/changelog/v1.11.0.md#codeql-embed-origin-hardening))

- **`/embed.js` builds the iframe from the parsed `data-kiln-origin` URL, and resize messages now work when that URL has a path. `kiln-types` can no longer emit code from a hostile schema's format version or type names. Third-party Actions are pinned to commit SHAs.**
  ([#3070](https://github.com/The-Verscienta/kiln_cms/issues/3070) · [long form](docs/changelog/v1.11.0.md#codeql-second-pass))

- **A referrer breakdown with `"< n"` and one `"hidden"` category no longer lets a reader who knows the rule recover the suppressed counts; such breakdowns now show every category hidden.**
  ([#2752](https://github.com/The-Verscienta/kiln_cms/issues/2752) · [long form](docs/changelog/v1.11.0.md#referrer-suppression-partner-bounds))

- **A referrer breakdown of 5 views or fewer over 4 sources or more, each below the threshold, now shows every category hidden, so an all-hidden breakdown on its own no longer gives its counts away.**
  ([#2981](https://github.com/The-Verscienta/kiln_cms/issues/2981) · [long form](docs/changelog/v1.11.0.md#referrer-breakdown-all-hidden))

- **A backup schedule change made while a marker sync is running now reaches the `.hold` markers right after that sync, not at the next 15-minute slot.**
  ([#2932](https://github.com/The-Verscienta/kiln_cms/issues/2932) · [long form](docs/changelog/v1.11.0.md#backup-hold-sync-after-change))

- **An in-app backup whose finish step was interrupted after it closed the run now completes and syncs its markers, instead of failing with "work state … missing".**
  ([long form](docs/changelog/v1.11.0.md#backup-finish-after-interruption))

- **A backup step run again after recording its work no longer lists its files twice, which made the off-site copy refuse the checksum file and fail the backup.**
  ([long form](docs/changelog/v1.11.0.md#backup-retried-step-duplicate-outputs))

- **A resume waiting to start (for the server with its files, or after a Cancel) shows on the Backups page with a Cancel for platform admins, so it no longer holds other backups back for up to an hour.**
  ([long form](docs/changelog/v1.11.0.md#backup-cancel-waiting-resume))

- **A finish step taken back from a stopped node stays finishing, so Cancel is refused until it completes (not yet when a node on an older release takes it back).**
  ([long form](docs/changelog/v1.11.0.md#backup-reclaimed-finish-stays-finishing))

- **A backup's finish step syncs the `.good` and `.hold` markers only while it still holds the backup lock.**
  ([long form](docs/changelog/v1.11.0.md#backup-finish-marker-sync-fenced))

- **A backup step that outlives its Cancel can no longer replace the backup's files: each file is written under the step's own temporary name, outside the backup lock, and only renamed into place while the step holds it.**
  ([long form](docs/changelog/v1.11.0.md#backup-step-files-fenced))

- **Erasure now deletes the account's linked newsletter subscriptions on every site, so the person's real address stops receiving newsletters, and Export my data lists them (without tokens).**
  ([#2991](https://github.com/The-Verscienta/kiln_cms/issues/2991) · [long form](docs/changelog/v1.11.0.md#erasure-deletes-newsletter-subscriptions))

- **Erasure now demotes every site membership of the account (viewer, no temporary tier, no audiences), so an erased person is on no roster, gets no mail and can't be given a tier back. Team marks the row Erased.**
  ([#2774](https://github.com/The-Verscienta/kiln_cms/issues/2774) · [long form](docs/changelog/v1.11.0.md#erasure-demotes-site-memberships))

- **A payment webhook for an erased member is acknowledged and changes nothing, instead of reviving the canceled membership, and no longer deadlocks with that member's erasure.**
  ([#2774](https://github.com/The-Verscienta/kiln_cms/issues/2774) · [long form](docs/changelog/v1.11.0.md#billing-webhook-erased-account))

- **Form mail jobs carry only ids, and form data and automation payloads are dropped from a job's row when it finishes and from Sentry events. Automation payloads stay plain while pending (Known issues).**
  ([#2992](https://github.com/The-Verscienta/kiln_cms/issues/2992) · [long form](docs/changelog/v1.11.0.md#form-automation-job-args))

- **Workflow and task mail queued before an erasure is no longer sent to the erased person; the jobs carry ids, not the address, title or names, and erasure strips the address from finished mail jobs.**
  ([#3019](https://github.com/The-Verscienta/kiln_cms/issues/3019) · [long form](docs/changelog/v1.11.0.md#workflow-task-mail-erased-recipient))

- **Workflow and task mail re-checks each event's own rule when it sends (a review request goes only to a current site admin, a publish notice only to the author, comment mail only to the thread or the author), and a task digest lists only the tasks still open and assigned.**
  ([#3037](https://github.com/The-Verscienta/kiln_cms/issues/3037) · [long form](docs/changelog/v1.11.0.md#workflow-task-mail-event-rule))

- **Account mail (password resets, sign-in links, alerts) queued before an erasure is no longer sent to the erased person: it is sent only while its account holds the address, and erasure withholds it.**
  ([#3035](https://github.com/The-Verscienta/kiln_cms/issues/3035) · [long form](docs/changelog/v1.11.0.md#account-mail-erased-recipient))

- **Docs: the data-flows guide lists the personal data held outside accounts (form submissions, suppression lists, fediverse followers, delivery logs, queued jobs), with retention and erasure for each, and what erasure does not reach.**
  ([#2978](https://github.com/The-Verscienta/kiln_cms/issues/2978) · [long form](docs/changelog/v1.11.0.md#data-flows-personal-data-rows))

- **An erased account can no longer be given a platform role, temporary role or audiences, and `mix kiln.deprecations` and its boot job leave erased accounts out.**
  ([#3010](https://github.com/The-Verscienta/kiln_cms/issues/3010) · [long form](docs/changelog/v1.11.0.md#erasure-refuses-platform-role))

- **Export my data now lists the account's site memberships, in any status, with what each grants.**
  ([#3010](https://github.com/The-Verscienta/kiln_cms/issues/3010) · [long form](docs/changelog/v1.11.0.md#export-lists-site-memberships))

- **The backup tools accept an `ecto://` URL with Ecto's own query parameters: `ssl=false` becomes `sslmode=disable`, and `pool_size`, `timeout` and `idle_interval` are left out.**
  ([long form](docs/changelog/v1.11.0.md#backup-url-ecto-query-params))

- **A database dump stuck behind a table lock gives up after `BACKUP_LOCK_WAIT_SECONDS` (default 600) and says so; a failed cron `pg_dump` records its own error in the manifest.**
  ([long form](docs/changelog/v1.11.0.md#backup-pg-dump-lock-wait))

- **A cron `backup.sh` and an in-app backup finishing together no longer publish a mixed `manifest.json`: every writer uses its own temporary name, and leftovers are removed after an hour (also by `backup.sh prune`).**
  ([long form](docs/changelog/v1.11.0.md#backup-manifest-temp-names))

- **A `pg_dump`, `tar` or `rclone` left running by a `backup.sh` killed with `kill -9` is now stopped by the script's heartbeat within 5 minutes.**
  ([long form](docs/changelog/v1.11.0.md#backup-sh-orphaned-child))

- **`restore.sh db` and `drill` verify the dump against its `kiln-db-<stamp>.sha256` before touching the database and refuse a mismatch; with no sidecar they warn and continue.**
  ([long form](docs/changelog/v1.11.0.md#restore-db-verifies-checksum))

- **A node whose heartbeat hangs on `BACKUP_DIR` still stops its backup steps after 90 s without a successful beat, and a hung `.kiln-dir-id` read no longer holds up the beat.**
  ([#2848](https://github.com/The-Verscienta/kiln_cms/issues/2848) · [long form](docs/changelog/v1.11.0.md#backup-self-fence-watchdog))

- **A `.kiln-dir-id.<uuid>.tmp` left by a node stopped mid-publish is removed after an hour, by the next in-app backup and by `backup.sh prune`.**
  ([#2849](https://github.com/The-Verscienta/kiln_cms/issues/2849) · [long form](docs/changelog/v1.11.0.md#backup-dir-id-temp-sweep))

- **A deferred A/V strip retries a passing read failure (a timeout, a `5xx`) instead of leaving the upload for the quarantine reaper, which now deletes a file only after purging its row. The 1.10.0 known issue #2835 could not occur; nothing to repair.**
  ([long form](docs/changelog/v1.11.0.md#av-strip-transient-read-retries))

- **A release page or calendar held open while the release moved can no longer reschedule, unschedule, archive, reopen or delete it over the newer state (rescheduling a published release shipped it twice); the page reloads and says so. The cron no longer ships a release unscheduled or moved as it fired.**
  ([long form](docs/changelog/v1.11.0.md#release-transitions-on-the-row))

- **An item added to a release as its go-live started is refused, instead of being left pending on the published release, where it blocked its content from every other release.**
  ([long form](docs/changelog/v1.11.0.md#release-items-during-go-live))

- **A scheduled publish, unpublish or archive does nothing when the record was archived, published, rescheduled or given a new expiry action as the job fired; it used to overwrite that change.**
  ([long form](docs/changelog/v1.11.0.md#scheduled-content-on-the-row))

- **A resume no longer runs from a copy of the backup's files on another host while the host that holds its directory is alive; the copy resumes once that host has stopped beating for 180 s.**
  ([#3090](https://github.com/The-Verscienta/kiln_cms/pull/3090) · [long form](docs/changelog/v1.11.0.md#backup-resume-source-host-first))

- **A last-good marker sync job on a node whose `BACKUP_DIR` hangs gives up after 5 s (id read) or 120 s (sync) instead of holding an Oban worker for as long as the mount hangs.**
  ([#3093](https://github.com/The-Verscienta/kiln_cms/pull/3093) · [long form](docs/changelog/v1.11.0.md#backup-marker-sync-hung-dir))

- **Cron and in-app backups that start in the same second no longer share a stamp: each side steps to a free one, so a failed cron run's cleanup can't remove the app's files.**
  ([#3096](https://github.com/The-Verscienta/kiln_cms/pull/3096) · [long form](docs/changelog/v1.11.0.md#backup-cron-app-parity))

- **A media part whose file list couldn't be fully written (for example a full disk) now fails, instead of archiving fewer files and passing verification.**
  ([#3097](https://github.com/The-Verscienta/kiln_cms/pull/3097) · [long form](docs/changelog/v1.11.0.md#backup-media-list-close))

- **The Backups and Schedule pages now say when `KILN_BACKUP_SCHEDULER_CRON` isn't a valid cron expression, or can only match a date that doesn't exist, instead of calling it "turned off"; a never-matching expression can no longer hang the Schedule tab.**
  ([#3098](https://github.com/The-Verscienta/kiln_cms/pull/3098) · [long form](docs/changelog/v1.11.0.md#backup-scheduler-cron-states))

- **A backup file refused off-site because its content changed is now kept beside the original as `<name>.refused-<UTC stamp>`, so a Resume no longer destroys the evidence; the run error names the path, and retention removes it after `BACKUP_KEEP_DAYS`.**
  ([#3100](https://github.com/The-Verscienta/kiln_cms/pull/3100) · [long form](docs/changelog/v1.11.0.md#backup-keep-refused-file))

- **A backup step that outlived its Cancel, or an earlier attempt of the same step, can no longer prune the resumed backup's units or overwrite its local off-site copies: the lease is now per attempt, and the prune step and uploads are fenced.**
  ([#3101](https://github.com/The-Verscienta/kiln_cms/pull/3101) · [long form](docs/changelog/v1.11.0.md#backup-fence-attempts-prune-offsite))

- **An upload stopped at the step's time limit on its last attempt no longer says it resumes on the next attempt, and a resumable upload's attempt count no longer grows when the same step claims it again.**
  ([#3102](https://github.com/The-Verscienta/kiln_cms/pull/3102) · [long form](docs/changelog/v1.11.0.md#backup-upload-resume-details))

- **Backups → Destinations: saving a form someone else changed since you opened it is refused instead of overwriting their change, two admins enabling at once can no longer exceed the 8-destination cap, the `BACKUP_RCLONE_REMOTE` row gets a Test, and the S3 form, failure tooltips and waiting-resume strip gain help text and links.**
  ([#3103](https://github.com/The-Verscienta/kiln_cms/pull/3103) · [long form](docs/changelog/v1.11.0.md#backup-destinations-tab-polish))

- **A backup that couldn't read its destinations and has no `BACKUP_RCLONE_REMOTE` now reads "not copied off-site" instead of "reached 0 of 1", and the partly off-site alarm clears once the destinations that failed are no longer configured.**
  ([#3104](https://github.com/The-Verscienta/kiln_cms/pull/3104) · [long form](docs/changelog/v1.11.0.md#backup-partial-offsite-status))

- **Canceling a backup no longer writes the admin's email into its run log (the audited security event keeps who canceled), and a console Cancel of a run whose resume is waiting to start is refused instead of being undone by the resume.**
  ([#3107](https://github.com/The-Verscienta/kiln_cms/pull/3107) · [long form](docs/changelog/v1.11.0.md#backup-cancel-followups))

- **`restore.sh` no longer fails a multi-part media restore at random with "… is not listed in … — nothing was extracted" (a broken pipe under `pipefail` made a listed part read as missing).**
  ([#3110](https://github.com/The-Verscienta/kiln_cms/pull/3110) · [long form](docs/changelog/v1.11.0.md#restore-sigpipe))

### Security

- **API keys of accounts erased before 0.9.0 no longer sign in, and the boot-time erasure backfill revokes them (GHSA-96vh-3m56-p8gx).**
  ([#3064](https://github.com/The-Verscienta/kiln_cms/pull/3064) · [long form](docs/changelog/v1.11.0.md#api-keys-of-erased-accounts))

- **A database URL's `?sslpassword=` (an encrypted client key's passphrase) no longer reaches the command line of pg_dump, pg_restore or psql, where every process on the host could read it: the URL is refused instead.**
  ([#3099](https://github.com/The-Verscienta/kiln_cms/pull/3099) · [long form](docs/changelog/v1.11.0.md#backup-url-sslpassword))

- **An in-app backup's `.work/<stamp>/state.json` no longer holds the raw `BACKUP_RCLONE_REMOTE`, connection-string credentials included.**
  ([#2220](https://github.com/The-Verscienta/kiln_cms/issues/2220) · [long form](docs/changelog/v1.11.0.md#backup-state-json-remote))

- **In-app backups and demo resets connect with the app's TLS settings (`PGSSLMODE`/`PGSSLROOTCERT` from `DATABASE_SSL`), so a dump no longer falls back to cleartext or skips the app's certificate check.**
  ([long form](docs/changelog/v1.11.0.md#backup-pg-tools-tls))

- **A `key=value` database connection string carrying a password is refused, instead of putting the password in `pg_dump`'s, `pg_restore`'s or `psql`'s command line.**
  ([long form](docs/changelog/v1.11.0.md#backup-conninfo-password-refused))

- **plug 1.20.4 fixes EEF-CVE-2026-120287: an unauthenticated multipart request made of empty parts or empty header lines no longer slips under the `:length` limit and holds many times its size in memory.**
  ([#3092](https://github.com/The-Verscienta/kiln_cms/pull/3092) · [long form](docs/changelog/v1.11.0.md#plug-multipart-framing-advisory))

## [1.10.1] - 2026-11-16

Long form: [docs/changelog/v1.10.1.md](docs/changelog/v1.10.1.md) —
the 1.10.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Fixed

- **The second-factor test of an open page reaching its deadline no longer fails on a slow runner: the deadline sat 600 ms after the test started, and a mount that outlasted it redirected first.**
  ([#2953](https://github.com/The-Verscienta/kiln_cms/pull/2953) · [long form](docs/changelog/v1.10.1.md#sfe-deadline-test-margin))

## [1.10.0] - 2026-11-15

Long form: [docs/changelog/v1.10.0.md](docs/changelog/v1.10.0.md) —
the 1.10.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.10.md](docs/whats-new/v1.10.md).

### Upgrade notes

- **`KilnCMS.Backups.Worker`, `Backups.enqueue/1` and the `backups` Oban queue
  are still here: 1.9.0 said this minor would remove them, and it doesn't. They
  stay deprecated for `Backups.request/2`; drain the `backups` queue before the
  release that removes them.**
  ([long form](docs/changelog/v1.10.0.md#kilncmsbackupsworker-backupsenqueue1-and-the-backups-oban-queue-are-still-here))

- **Run `mix ash.migrate` (new `webhook_endpoints.format`, default `kiln`, and nullable `notifications.details`). Before rolling back to 1.9, deactivate every Slack-format endpoint: 1.9 sends it the Kiln envelope, which Slack refuses, until it auto-disables.**
  ([long form](docs/changelog/v1.10.0.md#slack-webhooks-upgrade))

- **Run `mix ash.migrate` (new table `backup_schedules`, part of #2219). Nothing is scheduled until a platform admin creates one; rolling back is safe (an older release ignores the table, and no schedule fires).**
  ([long form](docs/changelog/v1.10.0.md#backup-schedules-upgrade))

- **Run `mix ash.migrate` (new nullable `backup_runs.dir_id`). During a rolling deploy an older node may run a backup resume unpinned; runs from before the upgrade are pinned on their first resume. Rolling back is safe.**
  ([#2815](https://github.com/The-Verscienta/kiln_cms/pull/2815) · [long form](docs/changelog/v1.10.0.md#backup-run-dir-id-upgrade))

- **Run `mix ash.migrate` (new table `platform_security_alerts`). Blocked-address alerts are on for every site (up to one alert and one summary per 15 minutes; off under Security alerts → Blocked addresses). Existing webhook endpoints, Slack too, need `security.blocked_ip` ticked; until then a webhook-only site's "Security alerts reach someone" line reads Review.**
  ([long form](docs/changelog/v1.10.0.md#blocked-ip-alerts-upgrade))

- **With the smart 404 guard on (`KILN_SCANNER_BLOCKING`), a search-engine claim whose reverse DNS gets no answer now counts toward the miss threshold unless the node's resolver is itself failing, checked by at most one PTR query a minute for `8.8.8.8`. No migration; rolling back is safe.**
  ([long form](docs/changelog/v1.10.0.md#crawler-verification-silent-ptr-upgrade))

- **`backup.sh` now refuses a `BACKUP_KEEP_DAYS` that is not a whole number of days from 1 to 2147483647, and keeps 14. A host that set `0` keeps 14 days of backups (check the disk); one that set `14d` on Linux, which pruned nothing, deletes backups older than 14 days at its next prune.**
  ([#2834](https://github.com/The-Verscienta/kiln_cms/pull/2834) · [long form](docs/changelog/v1.10.0.md#backup-keep-days-upgrade))

- **Replace `scripts/backup.sh` on every host: an older copy doesn't keep a live run's `.partial` files fresh, so a run quiet for 3 h can be recorded as Interrupted. Old killed-run leftovers appear once as failed "Interrupted" runs, and `prune` now deletes abandoned `.partial` files.**
  ([#2850](https://github.com/The-Verscienta/kiln_cms/pull/2850) · [long form](docs/changelog/v1.10.0.md#cron-killed-run-recovery-upgrade))

- **New scheduled egress: one node fetches Google's, Bing's, Apple's and DuckDuckGo's crawler IP lists over HTTPS every 6 h; allow the four hosts or set `KILN_CRAWLER_RANGES=false`. DuckDuckBot outside its list is now charged as no user agent and counted by the 404 guard. No migration; rollback safe.**
  ([long form](docs/changelog/v1.10.0.md#crawler-ip-ranges-upgrade))

- **Run `mix ash.migrate` (new table `site_second_factor_policy`, and `users.inserted_at`, which existing accounts get as the migration time). Nothing is enforced until a site requires it (next entry). Part of #2247.**
  ([long form](docs/changelog/v1.10.0.md#second-factor-policy-upgrade))

- **Two-step sign-in can now be required per site: nothing changes until an admin saves it at `/editor/two-factor`. Then a held person's JWTs get `403 second_factor_required` (API keys are exempt), and held people set up on the main host (`PHX_HOST`), which they must reach; rolling back drops it silently.**
  ([long form](docs/changelog/v1.10.0.md#second-factor-enforcement-upgrade))

- **Yearly rules with BYMONTH, BYMONTHDAY or BYDAY, monthly BYDAY with BYMONTHDAY, BYMONTH on daily and weekly rules, and a repeated weekly BYDAY now expand per RFC 5545, as subscribed calendars showed them (`FREQ=YEARLY;BYDAY=2TU` is January's). Next dates are recomputed ~10 min after boot on the new `occurrence_backfill` queue; a hand-built Oban `queues:` must add `occurrence_backfill: 1`. Rollback safe.**
  ([#2864](https://github.com/The-Verscienta/kiln_cms/pull/2864) · [long form](docs/changelog/v1.10.0.md#event-recurrence-rfc-upgrade))

- **Check your own rclone, monitoring or retention filters over backups: `kiln-media-*.tar.gz` already matched media parts (1.9.0's note was wrong), but it and `kiln-db-*.dump` drop the `.sha256` sidecars, and a part set without one won't restore by default. Add `--include "kiln-media-*.sha256"` and `"kiln-db-*.sha256"`; don't widen to `kiln-media-*`.**
  ([#2889](https://github.com/The-Verscienta/kiln_cms/pull/2889) · [long form](docs/changelog/v1.10.0.md#backup-offsite-filter-sidecar-upgrade))

- **Run `mix ash.migrate` (new nullable `users.totp_secret_encrypted` and `users.totp_pending_secret_encrypted`). About 10 minutes after boot a job moves authenticator-app secrets out of the plaintext columns; to roll back after that, first run `KilnCMS.Accounts.TotpSecretBackfill.revert()` on a node of this release.**
  ([long form](docs/changelog/v1.10.0.md#totp-secrets-encrypted-upgrade))

- **Before a backup schedule keeps backups past `BACKUP_KEEP_DAYS`, replace `scripts/backup.sh` on every host where cron prunes: an older copy ignores the new `kiln-<stamp>.hold` markers and deletes them. Set keep values after a rolling deploy finishes. No migration; rolling back is safe.**
  ([#2930](https://github.com/The-Verscienta/kiln_cms/pull/2930) · [long form](docs/changelog/v1.10.0.md#backup-schedule-keep-upgrade))

### Breaking

- **`/ws/gql` refuses a connect whose token does not verify (expired, revoked, garbled JWT, or a `kiln_` API key), with a `403` handshake, where it connected as anonymous; `KILN_API_REJECT_INVALID_BEARER=false` restores that.**
  ([long form](docs/changelog/v1.10.0.md#ws-gql-refuses-unverified-bearer))

- **Overlay code: `purge_media_item` takes only a trashed item; the media system actor must use the new `purge_quarantined_media_item` (system-only); `restore_media_item` refuses an item no longer in the trash (`StaleRecord`).**
  ([#2836](https://github.com/The-Verscienta/kiln_cms/pull/2836) · [long form](docs/changelog/v1.10.0.md#media-purge-quarantined))

- **Custom-field API: requests that used to succeed are now a `400`: `[]` for a single custom field (it cleared it), a list beside `ilike` or a media or reference `eq`/`not_eq` (it was joined into one string), a `null` `ilike` operand, and a `{year, month, day}` object as a date or date-time filter operand. `not_eq` on a tidied field can now exclude more records.**
  ([#2857](https://github.com/The-Verscienta/kiln_cms/pull/2857) · [long form](docs/changelog/v1.10.0.md#custom-field-api-stricter-shapes))

### Known issues

- **Backups History shows an "ok" off-site copy for a cron backup that failed.**
  ([#2485](https://github.com/The-Verscienta/kiln_cms/issues/2485) · [long form](docs/changelog/v1.10.0.md#backups-history-shows-an-ok-off-site-copy-for-a-cron-backup-that-failed))

- **GraphQL `customWhere` with `dateTime` can miss date-time list items saved
  with fractional seconds.**
  ([#2678](https://github.com/The-Verscienta/kiln_cms/issues/2678) · [long form](docs/changelog/v1.10.0.md#graphql-customwhere-with-datetime-can-miss-date-time-list-items-saved-with))

- **Renaming a field's section can move or leave its layout wrongly when another
  admin changed the same type meanwhile.**
  ([#2652](https://github.com/The-Verscienta/kiln_cms/issues/2652) · [long form](docs/changelog/v1.10.0.md#renaming-a-fields-section-can-move-or-leave-its-layout-wrongly-when-another))

- **On a site other than the default one, New draft and Translations can be
  offered or hidden by the default site's type scope.**
  ([#2599](https://github.com/The-Verscienta/kiln_cms/issues/2599) · [long form](docs/changelog/v1.10.0.md#on-a-site-other-than-the-default-one-new-draft-and-translations-can-be-offered))

- **Lock and teaser pages, embedded forms and newsletter confirmation mail can
  be in the wrong language on a multilingual site.**
  ([#2597](https://github.com/The-Verscienta/kiln_cms/issues/2597) · [long form](docs/changelog/v1.10.0.md#lock-and-teaser-pages-embedded-forms-and-newsletter-confirmation-mail-can-be-in))

- **A gallery carousel can't be scrolled with the keyboard.**
  ([#2590](https://github.com/The-Verscienta/kiln_cms/issues/2590) · [long form](docs/changelog/v1.10.0.md#a-gallery-carousel-cant-be-scrolled-with-the-keyboard))

- **The sign-in page on a site's own address offers "Use a passkey", which fails
  there.**
  ([#2827](https://github.com/The-Verscienta/kiln_cms/issues/2827) · [long form](docs/changelog/v1.10.0.md#the-sign-in-page-on-a-sites-own-address-offers-use-a-passkey-which-fails-there))

- **"Confirm it's you with your passkey" shows no passkey button.**
  ([#2887](https://github.com/The-Verscienta/kiln_cms/issues/2887) · [long form](docs/changelog/v1.10.0.md#confirm-its-you-with-your-passkey-shows-no-passkey-button))

- **A quarantined upload released while the quarantine reaper sweeps can stay in
  the library without its original file.**
  ([#2835](https://github.com/The-Verscienta/kiln_cms/issues/2835) · [long form](docs/changelog/v1.10.0.md#a-quarantined-upload-released-while-the-quarantine-reaper-sweeps-can-stay-in))

- **A recurrence rule with a date-time `UNTIL` (`…T000000Z`) can end a day early
  or late.**
  ([#2861](https://github.com/The-Verscienta/kiln_cms/issues/2861) · [long form](docs/changelog/v1.10.0.md#a-recurrence-rule-with-a-date-time-until-t000000z-can-end-a-day-early-or-late))

- **A member who starts checkout again for the tier they hold drops to
  "incomplete" and loses access.**
  ([#2747](https://github.com/The-Verscienta/kiln_cms/issues/2747) · [long form](docs/changelog/v1.10.0.md#a-member-who-starts-checkout-again-for-the-tier-they-hold-drops-to-incomplete))

### Added

- **Editors can create what they type in a reference field: opt in per field, and a name that is not found offers *Create “name” as a new Page* as a draft, connected at once; only where a new draft would pass the field's filter ([#2285](https://github.com/The-Verscienta/kiln_cms/issues/2285)).**
  ([long form](docs/changelog/v1.10.0.md#reference-selection-create))

- **The fields admin can set a reference field's `selection`: a "Which records can be picked" step with states, "only mine", order, tags, category and field conditions per target type, and a sentence that reads it back ([#2285](https://github.com/The-Verscienta/kiln_cms/issues/2285)).**
  ([long form](docs/changelog/v1.10.0.md#reference-selection-editor))

- **The reference picker, dropdown widget and reverse field now honor a field's `selection`: they list only records the field accepts, a footer names the active conditions, and an empty list says why; no admin editor yet ([#2285](https://github.com/The-Verscienta/kiln_cms/issues/2285)).**
  ([long form](docs/changelog/v1.10.0.md#reference-selection-picker))

- **A reference field can limit which records may be added to it (`selection` on its definition: states, "only mine", and per target type tags, category and custom-field values), enforced on every write path and reported by `GET /api/schema`; groundwork for the filtered picker, no editor yet ([#2285](https://github.com/The-Verscienta/kiln_cms/issues/2285)). Run `mix ash.migrate`.**
  ([long form](docs/changelog/v1.10.0.md#reference-selection-foundation))

- **In-app backup schedules (part of #2219): daily, weekly, every 2 weeks or monthly at a local time, managed by platform admins on the new Schedule tab of Backups (or from a release console). Sub-daily intervals aren't available yet.**
  ([long form](docs/changelog/v1.10.0.md#backup-schedules))

- **A backup schedule can keep its newest N backups however old (Keep the newest) and keep its own backups longer or shorter than `BACKUP_KEEP_DAYS` (Keep for (days)); `backup.sh prune` honors them through new `kiln-<stamp>.hold` markers (part of #2219).**
  ([#2930](https://github.com/The-Verscienta/kiln_cms/pull/2930) · [long form](docs/changelog/v1.10.0.md#backup-schedule-keep))

- **Webhook endpoints can post the site's security alerts into a Slack channel (or Mattermost, Rocket.Chat, Discord's `/slack`): choose Format → Slack (incoming webhook) when adding one. It takes security events only and has no signing secret to copy.**
  ([#2793](https://github.com/The-Verscienta/kiln_cms/issues/2793) · [long form](docs/changelog/v1.10.0.md#slack-webhook-format))

- **The editor's image picker (featured image, social image, image and gallery blocks, media fields) has its own Upload button and drop zone; the uploaded image is used right away.**
  ([#2791](https://github.com/The-Verscienta/kiln_cms/issues/2791) · [long form](docs/changelog/v1.10.0.md#image-picker-upload))

- **Security posture has a new site line, "Security alerts reach someone": Review when the site's alerts are turned off, or some or all of them would reach no admin and no webhook.**
  ([long form](docs/changelog/v1.10.0.md#posture-security-alerts-reach-someone))

- **Security alerts: a request refused by the site's block list raises a `blocked_ip` alert (and webhook `security.blocked_ip`) naming the matched rule, never the address.**
  ([#2245](https://github.com/The-Verscienta/kiln_cms/issues/2245) · [long form](docs/changelog/v1.10.0.md#blocked-ip-alerts))

- **Platform admins are alerted when a verified API key goes over a rate limit (`api_key_rate_limited`), and can turn that alert off under Security alerts → Platform alerts.**
  ([#2245](https://github.com/The-Verscienta/kiln_cms/issues/2245) · [long form](docs/changelog/v1.10.0.md#api-key-rate-limited-alerts))

- **At the two-step sign-in code prompt, an account that also has a passkey can finish with Use a passkey instead of a code (on the main or console host, not a site's own host).**
  ([#2247](https://github.com/The-Verscienta/kiln_cms/issues/2247) · [long form](docs/changelog/v1.10.0.md#passkey-at-code-prompt))

- **Account owners are emailed whenever an authenticator app is set up or replaced, or a passkey is added, with what to do if it wasn't them.**
  ([#2247](https://github.com/The-Verscienta/kiln_cms/issues/2247) · [long form](docs/changelog/v1.10.0.md#second-factor-added-email))

- **Search-engine claims are checked against Google's, Bing's, Apple's and DuckDuckGo's published crawler IP lists before DNS, so DuckDuckBot can be verified; new `KILN_CRAWLER_RANGES`, `KILN_CRAWLER_RANGES_CRON` and `ranges_fetch` metric.**
  ([#2586](https://github.com/The-Verscienta/kiln_cms/issues/2586) · [long form](docs/changelog/v1.10.0.md#crawler-ip-ranges))

- **A site admin can require two-step sign-in of admins, editors or everyone at `/editor/two-factor`, with a grace period; held accounts set up at `/account/two-factor` on the main or console host, password sessions confirming an emailed code. Closes the #2247 series.**
  ([long form](docs/changelog/v1.10.0.md#second-factor-requirement))

- **Security posture gains a "Two-step sign-in required" line (`core.second_factor_required`): Review while someone the site's requirement covers is in their grace period; N/A when the site doesn't require it, so no existing site's result changes. Closes #2252.**
  ([#2921](https://github.com/The-Verscienta/kiln_cms/pull/2921) · [long form](docs/changelog/v1.10.0.md#posture-second-factor-required))

- **Giving someone a role a site's two-step sign-in requirement covers warns the admin when they have no second factor (on the Team page before and after saving, and on adding a member, a temporary tier or an approved registration); the policy page is in the console menu as Organization → Two-step sign-in.**
  ([#2921](https://github.com/The-Verscienta/kiln_cms/pull/2921) · [long form](docs/changelog/v1.10.0.md#second-factor-promotion-warning))

- **Making an account a platform admin on Accounts (standing or temporary) warns when it has no second factor, naming the sites that would hold it at once and those that give a grace period, with the earliest deadline.**
  ([#2922](https://github.com/The-Verscienta/kiln_cms/pull/2922) · [long form](docs/changelog/v1.10.0.md#platform-promotion-warning))

- **The setting and logic behind requiring two-step sign-in (part of #2247), and an operator command to turn a site's requirement off: `KilnCMS.Release.second_factor_requirement_off/1`.**
  ([long form](docs/changelog/v1.10.0.md#second-factor-policy-groundwork))

- **New Prometheus counter `kiln_cms_api_invalid_bearer_count` (labels `enforced`, `surface`, `read`, `reason`; needs `KILN_METRICS_ENABLED`): the stale-token count that gates removing `KILN_API_REJECT_INVALID_BEARER` (ADR 0017).**
  ([#2907](https://github.com/The-Verscienta/kiln_cms/pull/2907) · [long form](docs/changelog/v1.10.0.md#invalid-bearer-metric))

### Changed

- **Backups Schedule tab: a save refused by another admin's change keeps the form open beside what you typed; "Last scheduled run" opens that run's History row; a weekday-only scheduler cron no longer warns all weekend; a demoted admin is sent to access-denied.**
  ([#2930](https://github.com/The-Verscienta/kiln_cms/pull/2930) · [long form](docs/changelog/v1.10.0.md#backup-schedule-tab-2875))

- **Node moves from 22.23.3 to 22.23.5 for building assets, in CI and in the release image (`.tool-versions`, Dockerfile `NODE_VERSION`). A project that builds Kiln from source should move its own `.tool-versions` to match.**
  ([#2927](https://github.com/The-Verscienta/kiln_cms/pull/2927) · [long form](docs/changelog/v1.10.0.md#node-22-23-5))

- **An account can hold at most 20 passkeys and add at most 5 an hour; the Passkeys section of the settings page says which limit refused.**
  ([#2247](https://github.com/The-Verscienta/kiln_cms/issues/2247) · [long form](docs/changelog/v1.10.0.md#passkey-limits))

- **Webhook URLs are masked (`https://host/…/last4`) on the Webhooks page, in the governance trail and its JSON/CSV exports (now also with `endpoint_id`), and in notices and logs. Reveal URL shows one; the edit form starts blank, and blank keeps the URL.**
  ([#2793](https://github.com/The-Verscienta/kiln_cms/issues/2793) · [long form](docs/changelog/v1.10.0.md#webhook-url-masking))

- **Select all in a webhook's event list no longer ticks the `security.*` events; the `security` group's own Select all still does.**
  ([#2793](https://github.com/The-Verscienta/kiln_cms/issues/2793) · [long form](docs/changelog/v1.10.0.md#webhook-select-all-skips-security))

- **No form field of any type can be named `website` (the spam trap's input) on add, rename or type change; a field that already is keeps working and is flagged "Reserved name" in the builder until renamed.**
  ([long form](docs/changelog/v1.10.0.md#form-field-name-website-reserved))

- **Contributors: the required `Compile, lint, scan & test` check also waits on docs, strict-tenancy, overlay drift, both clients and the ML job; every required job has a time limit.**
  ([#2801](https://github.com/The-Verscienta/kiln_cms/pull/2801) · [long form](docs/changelog/v1.10.0.md#ci-required-check-covers-more-jobs))

- **The fields admin says under Editor input that the choice changes only how editors fill a field in; the field's type and text format stay as they are.**
  ([#2880](https://github.com/The-Verscienta/kiln_cms/pull/2880) · [long form](docs/changelog/v1.10.0.md#editor-input-help-line))

- **Team says how long an invitation link lasts and links its guide, Settings says adding a passkey or authenticator app emails you, and `/sign-in/verify` says a passkey works too when one can.**
  ([#2885](https://github.com/The-Verscienta/kiln_cms/pull/2885) · [long form](docs/changelog/v1.10.0.md#account-screens-help-text))

- **Backups → History: a resumable run has a `?` tip beside Resume explaining what a resume reuses, and a media backup's "N parts" label links to how to restore a part set.**
  ([#2889](https://github.com/The-Verscienta/kiln_cms/pull/2889) · [long form](docs/changelog/v1.10.0.md#backup-history-resume-tip-parts-link))

- **Backups → Where backups go has a `?` saying that a backup copied off the host by hand needs its `.sha256` files with it; the built-in off-site copy already includes them.**
  ([#2915](https://github.com/The-Verscienta/kiln_cms/pull/2915) · [long form](docs/changelog/v1.10.0.md#backup-offsite-sha256-hint))

- **New guide "Take content down": unpublishing and archiving from the editor, the content list, a date, the calendar or a release, who may use each, and what each refusal message means.**
  ([#2893](https://github.com/The-Verscienta/kiln_cms/pull/2893) · [long form](docs/changelog/v1.10.0.md#take-content-down-guide))

- **Second-factor help matches the address: `/editor/two-factor` links to the main host's setup page from a site's own address and tells a passkey-only admin what works there, Settings says up front when the email code is owed, and "we'll email you" sits beside each add control on both setup pages.**
  ([#2899](https://github.com/The-Verscienta/kiln_cms/pull/2899) · [long form](docs/changelog/v1.10.0.md#second-factor-help-follows-the-host))

- **Calendar chips offer the drag and arrow keys only to someone who may move that date; the content list's bulk bar now says why it skipped rows.**
  ([#2916](https://github.com/The-Verscienta/kiln_cms/pull/2916) · [long form](docs/changelog/v1.10.0.md#calendar-drag-and-bulk-skip-reason))

- **MCP read tools' `custom_filter`, `custom_where` and `custom_sort` are documented (snake_case input, though some errors spell `notEq`/`dateTime`); JSON:API's `custom_where` takes one condition per query string, and the indexed form is a `400`.**
  ([#2914](https://github.com/The-Verscienta/kiln_cms/pull/2914) · [long form](docs/changelog/v1.10.0.md#mcp-custom-field-filters-documented))

- **`/account/two-factor` lists your passkeys with a trash button to remove one, so a reader, who can't open Settings, can remove a passkey and get past the 20-passkey limit.**
  ([#2920](https://github.com/The-Verscienta/kiln_cms/pull/2920) · [long form](docs/changelog/v1.10.0.md#setup-page-passkey-removal))

### Fixed

- **Backup Resume is safe: the re-open is atomic, Resume waits ~2.5 min after a Cancel, a step that outlived its Cancel can't overwrite state or history, a resume runs on the node with its files, and a refused one says why on its row.**
  ([#2815](https://github.com/The-Verscienta/kiln_cms/pull/2815) · [long form](docs/changelog/v1.10.0.md#backup-resume-safety))

- **Backups History judges each artifact and media part on its own, says "couldn't read" instead of "none yet" for an unlistable directory, reads the disk off the page with a 5 s timeout, and backs off a cron stamp whose import keeps failing.**
  ([#2939](https://github.com/The-Verscienta/kiln_cms/pull/2939) · [long form](docs/changelog/v1.10.0.md#backup-history-presence))

- **Security alerts: the inbox says each alert in the reader's language, a delivery that exhausts its attempts emits `alert_failed`, other sites' consoles show "N unread platform alerts", and the full-IP help text covers IPv6.**
  ([#2793](https://github.com/The-Verscienta/kiln_cms/issues/2793) · [long form](docs/changelog/v1.10.0.md#security-alert-gaps-2642))

- **Concurrent failed sign-ins on one site no longer queue on one database row; the failed-sign-in alert can now carry a count above 10.**
  ([long form](docs/changelog/v1.10.0.md#failed-sign-in-tally-sharded))

- **Duplicating a form whose autoresponder is on and uses `[field:…]` tokens works again; a `website` field is copied as `website_2`, and a field that can't be copied is named.**
  ([long form](docs/changelog/v1.10.0.md#form-duplicate-autoresponder))

- **Public forms show number and rating errors as translated sentences (the JSON API keeps its English), and the builder explains default values for choice fields and ratings.**
  ([long form](docs/changelog/v1.10.0.md#form-errors-translated))

- **A public form's error summary links move focus to radio buttons, checkbox groups and ratings (their first option); a hidden field's error is listed without a link.**
  ([long form](docs/changelog/v1.10.0.md#form-error-summary-focus))

- **The on-site thank-you page and "Form not found" page after a form submission render in the site's layout and language; the Back link refuses `//` and `/\` paths.**
  ([long form](docs/changelog/v1.10.0.md#form-thank-you-site-layout))

- **Custom content types on a site other than the default one are delivered again: `/api/content`, the passphrase unlock, related content, provenance and the visual-editing socket looked the type up on the default site.**
  ([#2787](https://github.com/The-Verscienta/kiln_cms/issues/2787) · [long form](docs/changelog/v1.10.0.md#dynamic-type-site-lookup))

- **A copy from storage that fails partway is now an error, not a short file treated as complete (direct uploads, audio/video metadata stripping), and `backup.sh verify` fails on a dump `pg_restore` cannot list.**
  ([#2787](https://github.com/The-Verscienta/kiln_cms/issues/2787) · [long form](docs/changelog/v1.10.0.md#storage-copy-and-backup-verify))

- **Console and API crash fixes: a task, menu item or calendar entry pointing at an archived content type; a nested custom-field filter value; a redirect from `/`; a non-object federation inbox body; a `return_to` with a backslash.**
  ([#2787](https://github.com/The-Verscienta/kiln_cms/issues/2787) · [long form](docs/changelog/v1.10.0.md#sweep-crash-fixes))

- **Wrong results fixed: the Home health panel's "most overdue" order, `@mentions` of names with accented letters, rating fields with a maximum below 1, and saved Presentation edits crashing an open preview.**
  ([#2787](https://github.com/The-Verscienta/kiln_cms/issues/2787) · [long form](docs/changelog/v1.10.0.md#sweep-wrong-results))

- **A federation delivery whose ledger row could not be read is retried instead of dropped, and scheduling a release with blocked items asks for confirmation on Schedule, not on a click of the date field.**
  ([#2787](https://github.com/The-Verscienta/kiln_cms/issues/2787) · [long form](docs/changelog/v1.10.0.md#sweep-federation-release))

- **Cron-only deployments now get the last-good backup marker: the app writes `kiln-<stamp>.good` every 15 minutes (`KILN_BACKUP_MARKER_SYNC_CRON`), so `backup.sh prune` keeps the newest verified backup.**
  ([long form](docs/changelog/v1.10.0.md#backup-marker-sync-cron-only))

- **On a cluster with a `BACKUP_DIR` per host, the last-good marker sync now reaches every host's directory each slot: each node's heartbeat gives a directory that holds backups its `.kiln-dir-id`. Exclude that file when cloning a backup directory.**
  ([#2850](https://github.com/The-Verscienta/kiln_cms/pull/2850) · [long form](docs/changelog/v1.10.0.md#backup-marker-sync-every-host))

- **A cron backup killed outright now shows in History as a failed "Interrupted" run after 3 quiet hours, and `backup.sh prune` clears its `.partial` files after 12, with no one stepping in.**
  ([#2850](https://github.com/The-Verscienta/kiln_cms/pull/2850) · [long form](docs/changelog/v1.10.0.md#cron-killed-run-recovery))

- **The 1.9.0 known issue "Resume on a failed backup says it is queued but never runs" was fixed in 1.9.0 itself (#2688); the resume is refused with a message instead.**
  ([long form](docs/changelog/v1.10.0.md#resume-behind-queued-resume-already-fixed))

- **`bin/kiln_cms eval 'KilnCMS.Release.reserved_paths()'` runs again: release tasks under
  `eval` read through the content cache, which only a serving node starts, instead of crashing.**
  ([#2713](https://github.com/The-Verscienta/kiln_cms/issues/2713) · [long form](docs/changelog/v1.10.0.md#release-eval-read-through))

- **The content editor's Featured image field shows an image older than the org's 500 most recent uploads, with its Remove link, instead of "None selected".**
  ([#2792](https://github.com/The-Verscienta/kiln_cms/issues/2792) · [long form](docs/changelog/v1.10.0.md#featured-image-older-than-picker-window))

- **The image build retries a failed GitHub release-asset download for about 4 minutes before failing, so a short CDN outage no longer fails `docker build`.**
  ([#2801](https://github.com/The-Verscienta/kiln_cms/pull/2801) · [long form](docs/changelog/v1.10.0.md#image-build-retries-downloads))

- **The Backups page shows recovery-point and last-good badges on History rows and a last-good summary, explains the backup queue under Back up now, and hides Cancel on a finishing row.**
  ([#2542](https://github.com/The-Verscienta/kiln_cms/issues/2542) · [long form](docs/changelog/v1.10.0.md#backups-page-markers-and-queue-help))

- **Media trash: Delete permanently no longer deletes a file someone restored (one trashed during upload processing included), and Restore or Delete on a stale row says whether it was restored or deleted.**
  ([#2836](https://github.com/The-Verscienta/kiln_cms/pull/2836) · [long form](docs/changelog/v1.10.0.md#media-trash-stale-actions))

- **The in-app backup, the demo reset and `backup.sh`, `restore.sh` and `staging.sh` accept an `ecto://` database URL, the documented form, which every dump used to fail on.**
  ([#2834](https://github.com/The-Verscienta/kiln_cms/pull/2834) · [long form](docs/changelog/v1.10.0.md#database-url-ecto-scheme))

- **`backup.sh` reads `BACKUP_KEEP_DAYS` like the app: anything but a whole number of days from 1 to 2147483647 keeps 14 and warns, instead of pruning nothing (`14d`), pruning all but a day (`0`) or writing an unreadable `manifest.json`.**
  ([#2834](https://github.com/The-Verscienta/kiln_cms/pull/2834) · [long form](docs/changelog/v1.10.0.md#backup-keep-days-validated))

- **A cached setting read inside a write transaction (site branding in a confirmation mail, the content-type registry) no longer takes a second pool connection while the transaction holds one, a deadlock risk under load: a hit is served, a miss reads on the transaction's connection and is not cached.**
  ([#2859](https://github.com/The-Verscienta/kiln_cms/pull/2859) · [long form](docs/changelog/v1.10.0.md#cache-fetch-in-transaction))

- **An object, or a list where one value goes, sent for a single custom field or a link value over JSON:API, GraphQL or MCP is a field error naming the field (`must be a single value, not an object or a list`), not a 500; a list on a text field is no longer joined into one string.**
  ([#2857](https://github.com/The-Verscienta/kiln_cms/pull/2857) · [long form](docs/changelog/v1.10.0.md#custom-field-value-shapes))

- **A custom-field filter with an object operand, or a list beside any operator but `in`, on a field, link field or list field is a `400 invalid_argument` naming the operator and field, not a 500 or a silently joined value.**
  ([#2857](https://github.com/The-Verscienta/kiln_cms/pull/2857) · [long form](docs/changelog/v1.10.0.md#custom-filter-operand-shapes))

- **`eq`, `not_eq` and `in` on a single string, URL, select, email, color, telephone, time or slug field (or a string, URL or select link field) also match the value as a save stores it (`#FFF` finds `#ffffff`, a label finds its option), fixing the 1.9.0 known issue #2677.**
  ([#2857](https://github.com/The-Verscienta/kiln_cms/pull/2857) · [long form](docs/changelog/v1.10.0.md#custom-filter-operands-tidied))

- **Restoring an event from the trash recomputes its next occurrence, fixing the 1.9.0 known issue #2621.**
  ([#2864](https://github.com/The-Verscienta/kiln_cms/pull/2864) · [long form](docs/changelog/v1.10.0.md#restored-event-next-occurrence))

- **Calendar clients no longer drop or add the last occurrence of a timed repeating event with an end date: the `.ics` `UNTIL` is now the end of that day in the event's time zone.**
  ([#2864](https://github.com/The-Verscienta/kiln_cms/pull/2864) · [long form](docs/changelog/v1.10.0.md#ics-until-end-of-local-day))

- **Docs: the data-flows subprocessor table now lists the default-on breached-password check (Have I Been Pwned), and every "no third-party requests" checklist names `BREACHED_PASSWORD_CHECK=false`, which `KILN_UPDATE_CHECK=false` does not cover.**
  ([#2865](https://github.com/The-Verscienta/kiln_cms/pull/2865) · [long form](docs/changelog/v1.10.0.md#data-flows-breached-password-egress))

- **Password policy no longer describes Off as "not looked up at all": it covers this site only, and only `BREACHED_PASSWORD_CHECK=false` stops the check server-wide. Docs: the staging scrub table lists all its purges.**
  ([#2885](https://github.com/The-Verscienta/kiln_cms/pull/2885) · [long form](docs/changelog/v1.10.0.md#password-policy-off-description))

- **Backup docs: the History import command for cron's backups now works (`bin/kiln_cms rpc`, not `bin/kiln eval`), and the manual multi-part media restore extracts only after a `--strict` checksum check passes.**
  ([#2889](https://github.com/The-Verscienta/kiln_cms/pull/2889) · [long form](docs/changelog/v1.10.0.md#backup-docs-import-and-manual-restore))

- **`mix kiln.gen.plugin` no longer tells you to run `mix kiln.gen.content <Type> --domain …`, which fails as an unknown option; its notice now lists the steps to write a plugin's content types by hand.**
  ([#2911](https://github.com/The-Verscienta/kiln_cms/pull/2911) · [long form](docs/changelog/v1.10.0.md#gen-plugin-content-types-next-step))

### Security

- **The astro-blog example moves to astro 7.4.7 (GHSA-r3h5-4585-7x3w,
  GHSA-mh32-jxcr-mh9f); it needs Node 22.23.4 or later.**
  ([#2929](https://github.com/The-Verscienta/kiln_cms/issues/2929))

- **`backup.sh`, `restore.sh` and `staging.sh` give the database password to `pg_dump`, `pg_restore` and `psql` as `PGPASSWORD`, never as an argument visible in `ps`, and no longer print it.**
  ([#2834](https://github.com/The-Verscienta/kiln_cms/pull/2834) · [long form](docs/changelog/v1.10.0.md#backup-scripts-password-out-of-argv))

- **Crawler verification: a lookup turned away as busy no longer spends the network and node lookup budgets, and verified crawlers keep their cached result through a flood of rejected lookups (own 10,000-entry cache).**
  ([#2588](https://github.com/The-Verscienta/kiln_cms/issues/2588) · [long form](docs/changelog/v1.10.0.md#crawler-verification-hardening))

- **Credential tokens in sign-in, invitation, preview and newsletter links are redacted from the request log and not recorded as missed paths.**
  ([#2449](https://github.com/The-Verscienta/kiln_cms/issues/2449) · [long form](docs/changelog/v1.10.0.md#token-paths-redacted-from-request-log))

- **Passkeys and the authenticator app are managed only on the main host and console hosts; `/editor/settings` on a site's own address links there instead, and passkey registration is pinned to the host that served it.**
  ([long form](docs/changelog/v1.10.0.md#second-factors-managed-on-setup-hosts))

- **Removing a passkey asks for a second factor (a fresh sign-in or an authenticator code), emails the account's owner and raises a `two_factor_disabled` alert, like turning off the authenticator app; turning the app off now emails the owner too.**
  ([long form](docs/changelog/v1.10.0.md#second-factor-removed-notice))

- **Authenticator-app (TOTP) secrets are stored encrypted with `SECRET_KEY_BASE`, like Kiln's other stored secrets, so a database dump, backup or staging clone without it carries no usable second factor.**
  ([long form](docs/changelog/v1.10.0.md#totp-secrets-encrypted))

## [1.9.2] - 2026-11-12

Long form: [docs/changelog/v1.9.2.md](docs/changelog/v1.9.2.md) —
the 1.9.2 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Fixed

- **Rejecting a registration with erasure now keeps an account that authored content of a
  project overlay's own types (or their versions): those columns are read off the content
  registry, not a list naming entries, pages and posts.**
  ([#2710](https://github.com/The-Verscienta/kiln_cms/issues/2710) · [long form](docs/changelog/v1.9.2.md#erasure-overlay-content))

- **The core suite passes under a project overlay: eight tests no longer assume the core
  registry, and the schema goldens are excluded (`:core_registry`) when one is compiled in.**
  ([#2710](https://github.com/The-Verscienta/kiln_cms/issues/2710) · [long form](docs/changelog/v1.9.2.md#overlay-safe-suite))

## [1.9.1] - 2026-11-11

Long form: [docs/changelog/v1.9.1.md](docs/changelog/v1.9.1.md) —
the 1.9.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Security

- **The image's `rclone` is now 1.76.0, which fixes two HIGH vulnerabilities in
  the 1.75.2 binary that 1.9.0 shipped: a denial of service in
  `golang.org/x/net/html` (CVE-2026-78661) and Go's `crypto/x509` accepting
  untrusted intermediate certificates (CVE-2026-111943).**
  ([long form](docs/changelog/v1.9.1.md#the-images-rclone-is-now-1760-which-fixes-two-high-vulnerabilities-in-the-1752))

## [1.9.0] - 2026-11-11

Long form: [docs/changelog/v1.9.0.md](docs/changelog/v1.9.0.md) —
the 1.9.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

What's new, with examples and migration steps: [docs/whats-new/v1.9.md](docs/whats-new/v1.9.md).

### Upgrade notes

- **Confirmation links mailed before the upgrade keep working, but the page now asks for the password chosen at sign-up. A client that posts to `/auth/user/confirm_new_user` itself must send `password` with the token. A magic-link sign-in to an unconfirmed account now replaces its password: the owner sets one by reset.**
  No migration; rolling back is safe.
  ([#2594](https://github.com/The-Verscienta/kiln_cms/issues/2594) · [long form](docs/changelog/v1.9.0.md#pre-hijack-takeover-upgrade))

- **If a CDN caches the site's pages, purge it after deploying (#2630).** Copies cached before the deploy still carry one visitor's CSRF token until they expire (up to about six minutes). No migration; ETags already change on deploy.
  ([#2630](https://github.com/The-Verscienta/kiln_cms/issues/2630) · [long form](docs/changelog/v1.9.0.md#shared-cache-session-free-upgrade))

- **Run `mix ash.migrate` (new table `instance_security_events`; moves existing `backup_canceled` events out of the default site's security log into it). Optional: `KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS` (default 365).**
  Rolling back moves them back to the default site's log before dropping the table; export the instance log first if you need it.
  ([#2541](https://github.com/The-Verscienta/kiln_cms/issues/2541) · [long form](docs/changelog/v1.9.0.md#instance-security-log-upgrade))

- **If the app's environment sets `BACKUP_RCLONE_REMOTE`, check it before deploying: the official image now ships `rclone` (pinned, checksum-verified), so in-app backups start copying there, and an unreachable or unconfigured remote fails them. On a custom image without `rclone`, the variable now fails every in-app backup: install `rclone` or unset it.**
  No migration; rolling the pin back is safe. The image grows by about 82 MiB.
  ([#2482](https://github.com/The-Verscienta/kiln_cms/issues/2482) · [long form](docs/changelog/v1.9.0.md#rclone-in-image-upgrade))

- **Run `mix kiln.reserved_paths` (in a release, `bin/kiln_cms eval 'KilnCMS.Release.reserved_paths()'`) to list pages slugged `access-denied` and path aliases under `/access-denied`, which the new access-denied page (#2143) shadows; give each a new slug or alias.** No migration; read-only.
  ([#2374](https://github.com/The-Verscienta/kiln_cms/issues/2374) · [long form](docs/changelog/v1.9.0.md#reserved-paths-upgrade))

- **Run `mix ash.migrate` (new nullable `backup_locks.waiting_*` columns; `backup_runs.scheduled_components` and `schedule_ids`, default empty). While older nodes still run, a database-only or media-only backup request may back up everything (part of #2219). Rolling back is safe.**
  ([#2685](https://github.com/The-Verscienta/kiln_cms/pull/2685) · [long form](docs/changelog/v1.9.0.md#backup-components-upgrade))

- **Update the host's copy of `scripts/backup.sh` so cron's prune honors the new `kiln-<stamp>.good` marker, which the app keeps on the newest verified backup of each component (part of #2219).** No migration; rolling back is safe.
  ([#2552](https://github.com/The-Verscienta/kiln_cms/pull/2552) · [long form](docs/changelog/v1.9.0.md#backup-last-good-marker-upgrade))

- **Before rolling back to v1.8.0, run `DELETE FROM notifications WHERE event IN ('registration_pending', 'security_alert', 'security_notice');` and `DELETE FROM api_keys WHERE access = 'draft_write';` (re-mint those keys after rolling forward; never `UPDATE` them). Back up, then delete every `key_value` and `telephone` custom field (and its values).**
  Fields of the other types added since v1.8.0, and the new scalar lists, load there but can fail to save or open; the long form has the queries and a console loop.
  ([#2606](https://github.com/The-Verscienta/kiln_cms/pull/2606) · [#2670](https://github.com/The-Verscienta/kiln_cms/pull/2670) · [long form](docs/changelog/v1.9.0.md#rollback-to-1-8-0-upgrade))

- **Run `mix ash.migrate` (new tables `security_alert_dispatches`, `site_security_alerts`; `users.notify_on_security_alert`, `NOT NULL DEFAULT true`). Site member admins now get security alert emails for every kind but failed sign-ins; platform admins get platform alerts they can't mute. A site with no member admins sends them to the platform admins.**
  The stolen-key email is now an alert, with the old email as fallback; alert email uses the instance relay. `security` is a reserved webhook namespace. Before rolling back past #2509, delete the new notifications and `api_key_reuse_detected` events.
  ([#2638](https://github.com/The-Verscienta/kiln_cms/pull/2638) · [long form](docs/changelog/v1.9.0.md#security-alerts-upgrade))

- **Every `/api/content` `ETag` and every Kiln-rendered page's `ETag` changes once on this deploy, so revalidating clients and CDNs get one round of `200`s. Page tags now also change on every deploy whose code or assets differ.**
  No migration; rolling the pin back is safe (another one-time round of `200`s).
  ([#2583](https://github.com/The-Verscienta/kiln_cms/pull/2583) · [long form](docs/changelog/v1.9.0.md#render-etags-upgrade))

- **Run `mix ash.migrate` (new nullable `site_branding.twitter_site`). Fired `json` artifacts move to `format_version` 4 (new `social` key) and re-fire on their first uncached read; on a large site, run `mix kiln.refire_all` after the deploy.**
  `/api/sync` mirrors and clients revalidating with `If-None-Match` keep the old body until a document is edited (#2463). Rolling the pin back is safe.
  ([#2582](https://github.com/The-Verscienta/kiln_cms/pull/2582) · [long form](docs/changelog/v1.9.0.md#twitter-card-upgrade))

- **Accepting an invitation now raises a member below the invited tier; before this, demoting or removing a member left their pending invitation live. For 7 days after upgrading, check Team → Pending invitations for such members and revoke those invitations.**
  No migration; rolling the pin back is safe.
  ([#2573](https://github.com/The-Verscienta/kiln_cms/pull/2573) · [long form](docs/changelog/v1.9.0.md#invitation-raise-tier-upgrade))

- **New on by default: with a plugin from Hex installed, opening System or Security posture asks hex.pm about it, which tells hex.pm that plugin's package name and version. Opt out with `KILN_PLUGIN_HEALTH_CHECK=false` (`KILN_UPDATE_CHECK=false` also does, unless the first is set).**
  No migration; rolling the pin back is safe.
  ([#2562](https://github.com/The-Verscienta/kiln_cms/pull/2562) · [long form](docs/changelog/v1.9.0.md#plugin-health-egress-upgrade))

- **Run `mix ash.migrate` (new tables `backup_locks`, `backup_node_beats`; `backup_runs` gains `chain_id` and status `canceled`). Backups run on a new Oban queue `backup_steps` (1 per node; add 1 to `POOL_SIZE`); drain the `backups` queue before the next minor. Node names must be unique.**
  Mid-deploy, don't start backups from an old node. Before rolling back, cancel running backups and relabel `canceled` runs, or roll forward.
  ([#2537](https://github.com/The-Verscienta/kiln_cms/pull/2537) · [long form](docs/changelog/v1.9.0.md#backup-step-chain-upgrade))

- **Run `mix ash.migrate` (new column `field_definitions.width`, new table `field_sections`). Field sync files exported from now on carry `width`, which builds from before this change refuse.** Rolling the pin back is safe.
  ([long form](docs/changelog/v1.9.0.md#field-layout-upgrade))

- **Run `mix ash.migrate` (new nullable `field_definitions.widget`, no backfill). Field-sync files now carry `"widget"`, which an older release's import refuses: upgrade the target first.** Rolling the pin back is safe.
  ([#2495](https://github.com/The-Verscienta/kiln_cms/pull/2495) · [long form](docs/changelog/v1.9.0.md#field-widgets-upgrade))

- **Run `mix ash.migrate` (new table `site_registration`; `org_memberships` gains `status` and `decided_at`). Turn registration approval on only once every node runs this release: an older node reads a waiting registration as an active viewer.**
  Before rolling back, anonymize the waiting and rejected accounts you don't want (don't delete their rows) and delete the three `registration_*` security events (#2509), or roll forward.
  ([#2512](https://github.com/The-Verscienta/kiln_cms/pull/2512) · [long form](docs/changelog/v1.9.0.md#registration-approval-upgrade))

- **Run `mix ash.migrate` (`users.notify_on_registration`, `NOT NULL DEFAULT true`). A node on an older release can't load the new `registration_pending` notification: during a rolling deploy and after a rollback, an admin's bell there shows the count but an empty list and Mark all read fails (#2509).**
  Before rolling back, run `DELETE FROM notifications WHERE event = 'registration_pending'`, or roll forward.
  ([#2517](https://github.com/The-Verscienta/kiln_cms/pull/2517) · [long form](docs/changelog/v1.9.0.md#registration-notifications-upgrade))

- **Run `mix ash.migrate` (`org_memberships.created_account`, `site_registration.approval_for_site_sso`, both `NOT NULL DEFAULT false`). Turn on Registrations → "New accounts from this site's single sign-on wait for approval too" only once every node runs this release: an older node makes those accounts active viewers.**
  ([#2519](https://github.com/The-Verscienta/kiln_cms/pull/2519) · [long form](docs/changelog/v1.9.0.md#registration-invitations-sso-upgrade))

- **Run `mix ash.migrate` (`site_registration.rejected_accounts`, `NOT NULL DEFAULT 'keep'`). Set Registrations → "When you reject someone" to erase only once every node runs this release: an older node takes no account lock, so an erasure can race its membership, billing, key and confirmation writes.**
  Rolling the pin back is safe; accounts already erased stay erased.
  ([#2527](https://github.com/The-Verscienta/kiln_cms/pull/2527) · [long form](docs/changelog/v1.9.0.md#registration-erasure-upgrade))

- **Before rolling back to a build that has the security log but predates sign-in unlock links, delete the `sign_in_unlock_requested`, `sign_in_unlocked` and `sign_in_unlock_refused` security events, or roll forward.**
  No migration. An older build cannot load those rows, which breaks that site's security log and CSV, and erasing a person named in one (#2509). v1.8.0 has no security log and is unaffected.
  ([#2510](https://github.com/The-Verscienta/kiln_cms/pull/2510) · [long form](docs/changelog/v1.9.0.md#sign-in-unlock-upgrade))

- **Run `mix ash.migrate` (`forms` and `form_submissions` each gain a `challenge` column). A custom asset build or overlay Dockerfile that does not run `mix assets.deploy` must also run `esbuild kiln_challenge_embed`.**
  Rolling the pin back is safe, but forms switched to a human-verification check stop asking, without a word, until you upgrade again.
  ([#2501](https://github.com/The-Verscienta/kiln_cms/pull/2501) · [long form](docs/changelog/v1.9.0.md#form-human-verification-upgrade))

- **Lists on number, date, link and other scalar custom fields: no migration, but before rolling back, don't edit those list fields or their records on the older release.**
  It clears `multiple` on such a field's definition when saved, keeping each list's first item, and stringifies a list written there.
  ([long form](docs/changelog/v1.9.0.md#scalar-list-fields-upgrade))

- **Run `mix ash.migrate` (new table `site_admin_allowlist`, then its `restrict_sign_in` column, `NOT NULL DEFAULT true`). Rolling the pin back turns every site's admin allowlist off without a word; while a list is on, members and apps calling `/api/auth/sign_in` sign in only from listed networks unless the site clears "Also restrict sign-in" (#2493).**
  Nothing changes until a site admin saves a list. Lock-out: `bin/kiln_cms rpc 'KilnCMS.Release.admin_allowlist(clear: true)'`.
  ([long form](docs/changelog/v1.9.0.md#admin-allowlist-upgrade))

- **Run `mix ash.migrate` (new table `site_session_policy`; `tokens` gains two nullable columns and an index built concurrently). Every signed-in browser request now reads its session's token row once.**
  Idle timeout is off by default; existing sessions stay signed in. Rolling the pin back is safe.
  ([long form](docs/changelog/v1.9.0.md#session-idle-timeout-upgrade))

- **In-app backups whose off-site copy fails now finish `Failed`, and both paths re-hash each file just before its off-site copy and refuse one that changed; check your rclone remote and credentials if backups turn red.** No migration; rolling back is safe.
  ([long form](docs/changelog/v1.9.0.md#backup-offsite-rehash-upgrade))

- **`scripts/backup.sh` now splits media into `.partNN.tar.gz` parts like the app (400 MB, no off switch), skips empty folders, honours `BACKUP_MEDIA_EXCLUDE` and needs GNU tar or bsdtar; `restore.sh` refuses a part set with no sidecar unless `RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1`.** No migration.
  ([long form](docs/changelog/v1.9.0.md#backup-sh-media-parts-upgrade))

- **Run `mix ash.migrate` (new table `site_bot_budgets`). Scripts (`curl`, Go, Java, Python) now get 150 public-page requests a minute per address, not 300, and requests with no user agent 60; one count is shared per address.** Rolling the pin back is safe.
  ([#2470](https://github.com/The-Verscienta/kiln_cms/pull/2470) · [long form](docs/changelog/v1.9.0.md#bot-budgets-upgrade))

- **New on by default: nodes ask their DNS resolver about the address of any visitor claiming to be a search engine. Allow outbound DNS (PTR, A, AAAA), set `TRUSTED_PROXIES` behind a proxy, or set `KILN_CRAWLER_VERIFICATION=false`. With smart 404 blocking on, link-preview fetchers are no longer exempt.**
  No migration; rolling the pin back is safe.
  ([#2591](https://github.com/The-Verscienta/kiln_cms/pull/2591) · [long form](docs/changelog/v1.9.0.md#verified-search-bots-upgrade))

- **Run `mix ash.migrate` (new table `invitations`). A new daily job prunes invitations 30 days past expiry; no setting.** Rolling the pin back is safe; pending invitation links stop working until you upgrade again.
  ([#2448](https://github.com/The-Verscienta/kiln_cms/pull/2448) · [long form](docs/changelog/v1.9.0.md#team-invitations-upgrade))

- **Run `mix ash.migrate` (new tables `security_events` and `site_security_log`); overlays that restate `:ash_domains` must add `KilnCMS.Security`. A new daily prune job is on by default (`KILN_SECURITY_LOG_PRUNE_CRON`, 365-day window).** Rolling the pin back is safe.
  ([#2441](https://github.com/The-Verscienta/kiln_cms/pull/2441) · [long form](docs/changelog/v1.9.0.md#security-log-upgrade))

- **App-made media backups may be several `kiln-media-<stamp>.partNN.tar.gz` files: update any script that globs `kiln-media-*.tar.gz`; after a rollback they do not show in History.** No migration.
  ([#2218](https://github.com/The-Verscienta/kiln_cms/issues/2218) · [long form](docs/changelog/v1.9.0.md#backup-media-parts-upgrade))

- **Run `mix ash.migrate` (new table `backup_runs`); overlays that restate `:ash_domains` must add `KilnCMS.Backups`.** Rolling the pin back is safe.
  ([#2217](https://github.com/The-Verscienta/kiln_cms/issues/2217) · [long form](docs/changelog/v1.9.0.md#backup-history-upgrade))

- **Run `mix ash.migrate` (new table `site_password_policy`, no data change). Password changes now call the Have I Been Pwned range API by
  default; air-gapped deployments set `BREACHED_PASSWORD_CHECK=false`.** Rolling the pin back is safe.
  ([#2240](https://github.com/The-Verscienta/kiln_cms/issues/2240) · [long form](docs/changelog/v1.9.0.md#breached-password-upgrade))

- **API consumers: a stale, expired or garbled `Authorization: Bearer` JWT is now a 401 (`invalid_token`), not anonymous
  data. Fix the client; `KILN_API_REJECT_INVALID_BEARER=false` restores the old fallback for this release only.**
  ([#2161](https://github.com/The-Verscienta/kiln_cms/issues/2161) · [long form](docs/changelog/v1.9.0.md#reject-invalid-bearer-default-on))

- **Overlays: run `mix ash.codegen`. Content tables gain a generated `name_lexemes`
  column, filled for every row by the migration (a table rewrite). Nothing else to run.**
  ([long form](docs/changelog/v1.9.0.md#search-name-lexemes-upgrade))

- **Overlays: run `mix ash.codegen` and commit the migration. Existing content types gain the `kiln_reporting_v1` SQL views.**
  Additive; re-run `mix kiln.reporting.sql` grants after upgrading.
  ([long form](docs/changelog/v1.9.0.md#reporting-views-upgrade))

- **Content tables gain a GIN index on `custom_fields`, built concurrently: slow on a large
  `entries`; a failed build leaves an INVALID index to drop. Overlays run `mix ash.codegen`.**
  ([#2321](https://github.com/The-Verscienta/kiln_cms/pull/2321) · [long form](docs/changelog/v1.9.0.md#custom-fields-gin-upgrade))

- **Overlays: run `mix ash.codegen` again for the per-document `noindex` / `nofollow` columns
  on your content types. Both are additive (`NOT NULL DEFAULT false`); `type_definitions` gains two too.**
  ([long form](docs/changelog/v1.9.0.md#robots-flags-upgrade))

- **Overlays and plugins: the field type names `email`, `telephone`, `color`, `slug`, `time`, `json`, `range`, `key_value` and `link` are now built in. Rename a type that uses one; stored definitions with that name get the new strict check.**
  ([long form](docs/changelog/v1.9.0.md#builtin-field-type-names-upgrade))

- **Overlays: run `mix ash.codegen`, commit the migration and run `mix ash.migrate`. Users, memberships and roles gain a `field_read_grants` column.**
  Additive (`NOT NULL DEFAULT '{}'`). Rolling the pin back is safe for data, but an older release ignores read grants, so a private field you restricted shows to editors again.
  ([long form](docs/changelog/v1.9.0.md#custom-field-grants-upgrade))

- **Field definitions gain a `validation` column (`NOT NULL DEFAULT '{}'`, additive, safe to roll back). Overlays: run `mix ash.codegen`.
  `unique` fields have no database backstop; audit with `mix kiln.fields.duplicates`.**
  ([#2406](https://github.com/The-Verscienta/kiln_cms/pull/2406) · [long form](docs/changelog/v1.9.0.md#field-validation-upgrade))

- **Optional: `mix kiln.refire_all` after deploying puts the new code-block focus attributes into `:web` artifacts fired before the upgrade.**
  Revalidating clients get the new HTML; add `--notify` to tell webhook receivers too. No migration.
  ([#2467](https://github.com/The-Verscienta/kiln_cms/pull/2467) · [long form](docs/changelog/v1.9.0.md#focusable-code-blocks-upgrade))

- **Optional: `mix kiln.refire_all` after deploying puts the new table focus attributes, and the wrapper around old bare tables, into `:web` artifacts fired before the upgrade.**
  Same sweep and `--notify` choice as the code-block note above; no migration, safe to roll back.
  ([#2596](https://github.com/The-Verscienta/kiln_cms/pull/2596) · [long form](docs/changelog/v1.9.0.md#scrollable-tables-upgrade))

- **Forms: don't use the new field types until every node runs this release. A node on the
  previous release cannot load a form field with an unknown type, so the public form fails
  to load; rolling the image back breaks any form that uses them.**
  ([long form](docs/changelog/v1.9.0.md#form-field-types-upgrade))

### Breaking

- **Public pages take their language from the URL only. On a fallback page `<html lang>` and `Content-Language` now name the reader's (URL) language; the new `x-kiln-locale` header and `<article lang>` name the record's. Style articles with `.public-article:lang(xx)`, not `html[lang]`.**
  Unprefixed URLs serve only the default locale (a French-only page is a 404 there), and a form page or embed posts under a prefix. Headless APIs unchanged.
  ([#2646](https://github.com/The-Verscienta/kiln_cms/pull/2646) · [long form](docs/changelog/v1.9.0.md#public-chrome-follows-url-locale))

- **Overlay and plugin code: `restore_<type>_version` now refuses a record read before a later write (`StaleRecord`) and increments `lock_version`. Read the record again before restoring, and use the one it returns.**
  The revisions restore route answers a lost race with `409` `invalid_state_transition`, not `422`.
  ([#2616](https://github.com/The-Verscienta/kiln_cms/pull/2616) · [long form](docs/changelog/v1.9.0.md#restore-version-stale-struct))

- **Overlay and plugin code: `purge_<type>` and `purge_media_item` now refuse a record that isn't in the trash (`StaleRecord`). Trash it first (`destroy_<type>`).** The API never exposed `:purge`.
  ([#2609](https://github.com/The-Verscienta/kiln_cms/pull/2609) · [long form](docs/changelog/v1.9.0.md#purge-trashed-only))

- **Console and overlays: `Backups.enqueue/1` returns `{:ok, %{status:, chain:}}`, not an `Oban.Job`, and `Backups.Worker.run/3` requests a backup and waits for it instead of running it inline; both are deprecated for `Backups.request/2`.**
  ([#2537](https://github.com/The-Verscienta/kiln_cms/pull/2537) · [long form](docs/changelog/v1.9.0.md#backup-request-api))

- **Unpublishing and archiving need publish rights (admin, or editor where Team → Publishing allows). Upgraded sites default it off, so editors there lose both, and their `:read_write` keys get 403; an admin can choose Let editors publish.** No migration.
  ([long form](docs/changelog/v1.9.0.md#takedown-needs-publish-rights))

- **Overlays: `Accounts.Bootstrap.create_first_admin/1` returns `{:ok, user, notices}`, not `{:ok, user}`.**
  ([#2240](https://github.com/The-Verscienta/kiln_cms/issues/2240) · [long form](docs/changelog/v1.9.0.md#breached-password-bootstrap-return))

- **Registering no longer signs the user in: everyone is told to check their email and sent to `/sign-in`, and an address that already has an account gets no new row.**
  ([long form](docs/changelog/v1.9.0.md#registration-no-enumeration))

### Known issues

- **Resume on a failed backup says it is queued but never runs.**
  ([#2671](https://github.com/The-Verscienta/kiln_cms/issues/2671) · [long form](docs/changelog/v1.9.0.md#resume-on-a-failed-backup-says-it-is-queued-but-never-runs))

- **"Backup resumed", then nothing happens.**
  ([#2539](https://github.com/The-Verscienta/kiln_cms/issues/2539) · [long form](docs/changelog/v1.9.0.md#backup-resumed-then-nothing-happens))

- **Backups History shows an "ok" off-site copy for a cron backup that failed.**
  ([#2485](https://github.com/The-Verscienta/kiln_cms/issues/2485) · [long form](docs/changelog/v1.9.0.md#backups-history-shows-an-ok-off-site-copy-for-a-cron-backup-that-failed))

- **A cron backup stays "pending" in History forever.**
  ([#2478](https://github.com/The-Verscienta/kiln_cms/issues/2478) · [long form](docs/changelog/v1.9.0.md#a-cron-backup-stays-pending-in-history-forever))

- **A custom filter on an email, color, telephone or time field misses values
  written another way (`#FFF` vs `#ffffff`).**
  ([#2677](https://github.com/The-Verscienta/kiln_cms/issues/2677) · [long form](docs/changelog/v1.9.0.md#a-custom-filter-on-an-email-color-telephone-or-time-field-misses-values-written))

- **GraphQL `customWhere` with `dateTime` can miss date-time list items saved
  with fractional seconds.**
  ([#2678](https://github.com/The-Verscienta/kiln_cms/issues/2678) · [long form](docs/changelog/v1.9.0.md#graphql-customwhere-with-datetime-can-miss-date-time-list-items-saved-with))

- **Renaming a field's section can move or leave its layout wrongly when another
  admin changed the same type meanwhile.**
  ([#2652](https://github.com/The-Verscienta/kiln_cms/issues/2652) · [long form](docs/changelog/v1.9.0.md#renaming-a-fields-section-can-move-or-leave-its-layout-wrongly-when-another))

- **On a site other than the default one, New draft and Translations can be
  offered or hidden by the default site's type scope.**
  ([#2599](https://github.com/The-Verscienta/kiln_cms/issues/2599) · [long form](docs/changelog/v1.9.0.md#on-a-site-other-than-the-default-one-new-draft-and-translations-can-be-offered))

- **Lock and teaser pages, embedded forms and newsletter confirmation mail can
  be in the wrong language on a multilingual site.**
  ([#2597](https://github.com/The-Verscienta/kiln_cms/issues/2597) · [long form](docs/changelog/v1.9.0.md#lock-and-teaser-pages-embedded-forms-and-newsletter-confirmation-mail-can-be-in))

- **A gallery carousel can't be scrolled with the keyboard.**
  ([#2590](https://github.com/The-Verscienta/kiln_cms/issues/2590) · [long form](docs/changelog/v1.9.0.md#a-gallery-carousel-cant-be-scrolled-with-the-keyboard))

- **A media item trashed while quarantined, then restored, can still be
  permanently deleted from a media trash page loaded earlier.**
  ([#2610](https://github.com/The-Verscienta/kiln_cms/issues/2610) · [long form](docs/changelog/v1.9.0.md#a-media-item-trashed-while-quarantined-then-restored-can-still-be-permanently))

- **A restored event can show a stale next occurrence.**
  ([#2621](https://github.com/The-Verscienta/kiln_cms/issues/2621) · [long form](docs/changelog/v1.9.0.md#a-restored-event-can-show-a-stale-next-occurrence))

### Added

- **`GET /api/schema?format=openapi` and `mix kiln.export.schema --format openapi` serve the delivery schema as OpenAPI 3.1 components, with explicit discriminator mappings; `mix kiln.export.schema --check PATH` fails CI when committed types are stale.**
  Clients: `kiln.schemaComponents()` (`@kiln-cms/client`), `KilnClient.schema(format: :openapi)`. Guide: [docs/native-apps.md](docs/native-apps.md#generate-from-openapi-components).
  ([#2274](https://github.com/The-Verscienta/kiln_cms/issues/2274) · [long form](docs/changelog/v1.9.0.md#schema-openapi-and-check))

- **`GET /api/schema?format=swift|kotlin` serves the native-app models the Mix task writes, `?package=` sets the Kotlin package (invalid: `400` `invalid_package`), and `mix kiln.export.schema` writes and `--check`s the `typescript-graphql`, `swift-graphql` and `kotlin-graphql` formats.**
  ([#2362](https://github.com/The-Verscienta/kiln_cms/issues/2362) · [#2363](https://github.com/The-Verscienta/kiln_cms/issues/2363) · [long form](docs/changelog/v1.9.0.md#schema-swift-kotlin-formats))

- **Forms: new field types `radio`, `checkboxes`, `phone`, `url`, `hidden`, `number`
  (min/max/step) and `rating`, validated server-side, in the builder, the public form, `GET /api/forms/<slug>`
  (new `min`/`max`/`step` keys), mail, entries, CSV and the `form.submitted` payload.**
  ([#2261](https://github.com/The-Verscienta/kiln_cms/issues/2261) · [long form](docs/changelog/v1.9.0.md#form-field-types))

- **`GET /api/feed` streams the change feed as Server-Sent Events: `published`, `updated` and `withdrawn` with identifiers only, the anonymous view whatever the credential, resumable by `Last-Event-ID` (every id is a `/api/sync` cursor) for 24 hours or 1,000 events.**
  Refusals are a `200` with `event: busy` that `EventSource` retries; caps are per node. A boot job records the documents already public, so `/api/sync` deletes may now name those too. Guide: [docs/headless-consumer-guide.md](docs/headless-consumer-guide.md#live-updates-follow-the-change-feed).
  ([#2275](https://github.com/The-Verscienta/kiln_cms/issues/2275) · [long form](docs/changelog/v1.9.0.md#change-feed-sse))

- **An instance security log, for platform admins only: events about the whole installation rather than one site, starting with canceled backups, which no longer appear in the default site's Security log. Security log → Instance log, or `/editor/instance-security-log`, with filters and CSV.**
  Guide: [docs/security-events.md](docs/security-events.md#the-instance-log).
  ([#2541](https://github.com/The-Verscienta/kiln_cms/issues/2541) · [long form](docs/changelog/v1.9.0.md#instance-security-log))

- **Releases document themselves: a `### Known issues` changelog section, which `mix kiln.update` prints for the target release, and a What's new guide per minor release under `docs/whats-new/`, listed on /docs.**
  Process: [docs/releasing.md](docs/releasing.md#documenting-a-release); `/release-docs` runs it.
  ([#2697](https://github.com/The-Verscienta/kiln_cms/issues/2697) · [long form](docs/changelog/v1.9.0.md#release-documentation))

- **`GET /api/security/posture` returns the Security posture checks as JSON for monitoring: an administrator's JWT or API key (never `draft_write`), behind the site's admin allowlist, no details, cached 30 s per node.**
  The allowlist's JSON refusals now read "Not available from this network" / "Temporarily unavailable" (codes unchanged). Guide: [docs/api.md](docs/api.md#security-posture-monitoring).
  ([#2521](https://github.com/The-Verscienta/kiln_cms/issues/2521) · [#2648](https://github.com/The-Verscienta/kiln_cms/pull/2648) · [long form](docs/changelog/v1.9.0.md#security-posture-json))

- **Back up only the database or only the media from a release console (`KilnCMS.Backups.request([components: [:db]], actor)`); the Backups page and the overview report each component's last backup and alarm when either failed or went stale (part of #2219).**
  Guide: [docs/backups.md](docs/backups.md#back-up-only-the-database-or-only-the-media).
  ([#2685](https://github.com/The-Verscienta/kiln_cms/pull/2685) · [long form](docs/changelog/v1.9.0.md#backup-components))

- **Security alerts: site admins get a bell notice and an email when someone becomes an admin, a role is raised, an account is locked out, two-factor is turned off or single sign-on changes; platform admins when a platform admin or API key is created or a stolen key is reused. Organization → Security alerts picks the kinds.**
  One alert per kind per 15 minutes plus a summary; opt-in `security.*` webhook events; turning alerts down sends the site's member admins a notice nobody can mute. Guide: [docs/security-alerts.md](docs/security-alerts.md).
  ([#2638](https://github.com/The-Verscienta/kiln_cms/pull/2638) · [long form](docs/changelog/v1.9.0.md#security-alerts))

- **Security posture gains a Security notices for Kiln line (`core.security_notices`): Fix now, at any severity, when a published notice's affected range covers the running Kiln. System's Updates card shows the same.**
  Off with `KILN_UPDATE_CHECK=false`; shares the plugin check's notices fetch, which `KILN_PLUGIN_HEALTH_CHECK=false` no longer stops. Guide: [docs/security-posture.md](docs/security-posture.md#security-notices-for-kiln).
  ([#2628](https://github.com/The-Verscienta/kiln_cms/pull/2628) · [long form](docs/changelog/v1.9.0.md#core-security-notices))

- **A site can index custom fields for range filters and `custom_sort`: list the field names in `config :kiln_cms, :indexed_custom_fields`, run `mix ash.codegen`, and `gt`/`gte`/`lt`/`lte` and sort-with-a-limit on them read an index instead of scanning the table.**
  Two btrees per name per content table (ascending and descending), built concurrently; nothing is indexed by default, and `mix kiln.custom_fields.index --check` reports drift. Cost and limits: [docs/json-api.md](docs/json-api.md#which-custom-filters-use-an-index), [ADR 0025](docs/decisions/0025-a-site-declares-which-custom-fields-get-range-and-sort-indexes-in-config.md).
  ([#2359](https://github.com/The-Verscienta/kiln_cms/issues/2359) · [#2551](https://github.com/The-Verscienta/kiln_cms/pull/2551) · [long form](docs/changelog/v1.9.0.md#custom-field-range-index))

- **`mix kiln.refire_all --notify` (`KilnCMS.Firing.Sweep.run(notify: true)`) announces each re-fired document to webhook endpoints and the change feed as `<type>.updated` with `"reason": "refire"`, which `Firing.refire/3`'s `updated` now carries too.**
  Not to automation, federation or the CDN purge. Guide: [docs/releasing.md](docs/releasing.md#re-render-published-content-after-an-upgrade).
  ([#2583](https://github.com/The-Verscienta/kiln_cms/pull/2583) · [long form](docs/changelog/v1.9.0.md#refire-notify))

- **Site admins can set the site's X (Twitter) username under Branding, sent as `twitter:site`. Link-preview tags never go out empty, images are absolute on the site's own host, and the `json` artifact gains `social`.**
  Guide: [docs/seo.md](docs/seo.md#link-previews-open-graph-and-x-twitter-cards). Remove any `twitter:site` added under Code injection, or it appears twice.
  ([#2582](https://github.com/The-Verscienta/kiln_cms/pull/2582) · [long form](docs/changelog/v1.9.0.md#twitter-card-tags))

- **Operations → System → Plugins shows whether each plugin still checks out: changed on Hex since this build, a security notice, retired or unmaintained on Hex, or a `kiln_plugin` requirement this Kiln doesn't meet. Security posture gains an Installed plugins line.**
  Unknown is never OK; git and path plugins can't be verified against Hex. `mix kiln.plugins.list --health` runs it too. Guide: [docs/security-posture.md](docs/security-posture.md#check-your-installed-plugins).
  ([#2562](https://github.com/The-Verscienta/kiln_cms/pull/2562) · [long form](docs/changelog/v1.9.0.md#plugin-health-checks))

- **A Slug field can now be marked unique: no two records of a content type (and
  language) may hold the same slug, on every way of saving.**
  ([#2433](https://github.com/The-Verscienta/kiln_cms/issues/2433) · [long form](docs/changelog/v1.9.0.md#a-slug-field-can-now-be-marked-unique-no-two-records-of-a-content-type-and))

- **In-app backups run as retried steps behind a cluster-wide lock: a second backup queues, a stopped node's step moves on, and platform admins can Cancel a running backup (audited, resumable).**
  Each step retries 4 times (1/5/15 min); database-only backups can now be resumed. Guide: [docs/backups.md](docs/backups.md#how-an-in-app-backup-runs-2218).
  ([#2537](https://github.com/The-Verscienta/kiln_cms/pull/2537) · [long form](docs/changelog/v1.9.0.md#backup-step-chain))

- **Site admins can see which security settings are on, and what to fix first, at Organization → Security posture; platform admins also see the installation's checks.**
  Read-only, ten checks; an unknown or broken check counts as a warning, never a pass. Plugins add checks with `security_checks/0` and `Kiln.Security.Check` (`kiln_plugin` 1.4). Guide: [docs/security-posture.md](docs/security-posture.md).
  ([#2520](https://github.com/The-Verscienta/kiln_cms/pull/2520) · [long form](docs/changelog/v1.9.0.md#security-posture))

- **Admins can lay out a type's custom fields as tabs, fieldsets or accordions, and set a field's width (full, half, a third), at Fields → Sections of.**
  Keyboard-accessible tabs in the editor; `GET /api/schema` adds `x-kiln-section-display` and `x-kiln-width`. Guide: [docs/extending-content.md](docs/extending-content.md#lay-out-custom-fields-as-tabs-fieldsets-or-columns).
  ([#2496](https://github.com/The-Verscienta/kiln_cms/issues/2496) · [long form](docs/changelog/v1.9.0.md#field-layout))

- **Admins can choose each custom field's editor input: radios or buttons for a select, checkboxes, one-line text, a reference dropdown, or a plugin type's own (`widget`).**
  Editor-only; nothing stored or delivered changes. Guide: [docs/extending-content.md](docs/extending-content.md#choose-how-editors-fill-in-a-field).
  ([#2495](https://github.com/The-Verscienta/kiln_cms/pull/2495) · [long form](docs/changelog/v1.9.0.md#field-widgets))

- **A site can hold new password sign-ups for an admin's approval: Sign-in & access → Registrations, then Approve or Reject each applicant.**
  Until approved an account can sign in but reads only what's public, on every site, and can't pay its way in. Guide: [docs/account-administration.md](docs/account-administration.md#approving-registrations).
  ([#2512](https://github.com/The-Verscienta/kiln_cms/pull/2512) · [long form](docs/changelog/v1.9.0.md#registration-approval))

- **Site admins get one bell notice and email per site when a confirmed applicant is waiting, and applicants are emailed when they're approved or rejected.**
  The notice collapses while unread, names no applicant, and is read by opening Registrations; mute the email under Your settings → Email notifications. Guide: [docs/account-administration.md](docs/account-administration.md#get-told-when-someone-is-waiting).
  ([#2517](https://github.com/The-Verscienta/kiln_cms/pull/2517) · [long form](docs/changelog/v1.9.0.md#registration-notifications))

- **Accepting an invitation, or Team's Add or invite, now approves the person's waiting or rejected registration on that site (an invitation overrides a rejection only if it is newer), and a site can hold new accounts from its own single sign-on for approval.**
  The SSO switch is on Registrations, separate from password sign-ups. Guide: [docs/account-administration.md](docs/account-administration.md#invitations-and-registrations).
  ([#2519](https://github.com/The-Verscienta/kiln_cms/pull/2519) · [long form](docs/changelog/v1.9.0.md#registration-invitations-sso))

- **A site can erase the account of an applicant it rejects whose email address was never confirmed: Registrations → Settings → "When you reject someone".**
  Off by default; only a standing admin's rejection erases, and only an account that is nothing but that registration. A confirmed rejection is always kept. Guide: [docs/account-administration.md](docs/account-administration.md#erase-unconfirmed-applicants-you-reject).
  ([#2527](https://github.com/The-Verscienta/kiln_cms/pull/2527) · [long form](docs/changelog/v1.9.0.md#registration-erasure))

- **Someone whose sign-in is paused after too many attempts can have a link emailed that lifts the pause: "Email me an unlock link" on the sign-in page.**
  The link lasts 15 minutes, works once and goes only to confirmed members of that site (3 an hour). It clears only the account pause, and the sign-in page still never says an account is paused. Guide: [docs/account-administration.md](docs/account-administration.md#lift-a-sign-in-pause-by-email).
  ([#2510](https://github.com/The-Verscienta/kiln_cms/pull/2510) · [long form](docs/changelog/v1.9.0.md#sign-in-unlock))

- **Plugins can add a human-verification provider (`challenge_providers/0`, `Kiln.Challenge.Provider`, new in `kiln_plugin` 1.4); the operator selects it with `CHALLENGE_PROVIDER=<id>`.**
  Checked once against the contract (and by `mix kiln.plugins.doctor`); an unknown or non-conforming provider leaves checks off with a boot warning. The core enforces the hostname and action a provider reports.
  ([#2507](https://github.com/The-Verscienta/kiln_cms/pull/2507) · [long form](docs/changelog/v1.9.0.md#challenge-provider-plugins))

- **Google reCAPTCHA v2 (the checkbox) is a second built-in human-verification provider, `CHALLENGE_PROVIDER=recaptcha`; Cloudflare Turnstile stays the recommended one.**
  Loaded and verified from `www.recaptcha.net` only, never `www.google.com`; v2 keys only; a wrong secret refuses every check. Guide: [Turn on reCAPTCHA](docs/human-verification.md#turn-on-recaptcha).
  ([#2507](https://github.com/The-Verscienta/kiln_cms/pull/2507) · [long form](docs/changelog/v1.9.0.md#recaptcha-provider))

- **Site admins can ask for a human-verification check (Turnstile) on each public form; a submission without a passing check is kept in Spam for review instead of being acted on.**
  Per form, off by default (Forms → General); `CHALLENGE_FORMS=false` turns every form off. `GET /api/forms/:slug` gains `challenge`; headless sites send `_kiln_challenge`.
  ([#2501](https://github.com/The-Verscienta/kiln_cms/pull/2501) · [long form](docs/changelog/v1.9.0.md#form-human-verification))

- **Operators can turn on an adaptive Cloudflare Turnstile check for password sign-in and registration with `CHALLENGE_PROVIDER`, `CHALLENGE_SITE_KEY` and `CHALLENGE_SECRET_KEY`; `/api/auth/sign_in` is only challenged with `CHALLENGE_API_SIGN_IN=true`.**
  Off until configured; deployment-wide; no migration. Guide: [docs/human-verification.md](docs/human-verification.md).
  ([#2249](https://github.com/The-Verscienta/kiln_cms/issues/2249) · [long form](docs/changelog/v1.9.0.md#human-verification))

- **Integer, float, date, date-time, time, URL, email, telephone, colour and slug custom fields can hold a list (Holds → A list in `/editor/fields`).**
  Stored as a JSON array of tidied values, one typed input per item in the editor; `custom_filter` takes `eq`/`in`/`has`/`has_all`/`has_none`/`count`. Guide: [docs/extending-content.md](docs/extending-content.md#make-a-field-hold-a-list-of-values).
  ([#2497](https://github.com/The-Verscienta/kiln_cms/issues/2497) · [long form](docs/changelog/v1.9.0.md#scalar-list-fields))

- **The admin allowlist has an "Also restrict sign-in" checkbox, on by default: cleared, members, readers and apps sign in from any network, at `/sign-in` and `POST /api/auth/sign_in` alike, while the console, `/setup` and their live pages stay behind the list.**
  Admins only; recorded as `sign_in` on `admin_allowlist_changed`. An admin's password then yields an API token anywhere, so require two-factor sign-in first. Guide: [Let members sign in from anywhere](docs/admin-allowlist.md#let-members-sign-in-from-anywhere).
  ([#2493](https://github.com/The-Verscienta/kiln_cms/issues/2493) · [long form](docs/changelog/v1.9.0.md#admin-allowlist-sign-in-toggle))

- **Site admins can restrict the console and every sign-in route, members' and `/api/auth/sign_in` included, to listed IPv4/IPv6 networks, at Configure → Sign-in & access → Admin allowlist.**
  Off by default; fails closed; API keys and issued tokens are not affected. Guide: [docs/admin-allowlist.md](docs/admin-allowlist.md).
  ([#2248](https://github.com/The-Verscienta/kiln_cms/issues/2248) · [long form](docs/changelog/v1.9.0.md#admin-allowlist))

- **Site admins can sign idle browsers out after 15 minutes to 24 hours (shorter for admins) and sign everyone out of the site at once, at Configure → Sign-in & access → Sessions.**
  Off by default; idle wins over "remember me"; API keys and headless tokens are not affected. Guide: [docs/account-administration.md](docs/account-administration.md#sign-people-out-when-idle).
  ([#2246](https://github.com/The-Verscienta/kiln_cms/issues/2246) · [long form](docs/changelog/v1.9.0.md#session-idle-timeout))

- **Optional smart 404 blocking: an address that racks up delivery 404s or probes `/wp-login.php`-style bait paths is blocked for an hour.**
  Off by default; turn on with `KILN_SCANNER_BLOCKING=1`. Guide: [docs/ip-blocking.md](docs/ip-blocking.md#block-scanners-automatically).
  ([#2471](https://github.com/The-Verscienta/kiln_cms/pull/2471) · [long form](docs/changelog/v1.9.0.md#scanner-404-blocking))

- **Public delivery throttles by user-agent class: scripts and clients with no user agent are refused sooner than browsers; admins can lower each class at Configure → Sign-in & access → Bot budgets.**
  Operators set the ceilings with `KILN_BOT_BUDGET_*_PERCENT`; a site may only lower them. Cost control, not security. Guide: [docs/bot-budgets.md](docs/bot-budgets.md).
  ([#2470](https://github.com/The-Verscienta/kiln_cms/pull/2470) · [long form](docs/changelog/v1.9.0.md#bot-budgets))

- **Search-engine claims are checked by reverse and forward DNS; a claim proven false is charged as no user agent (60 a minute by default), and a search-engine budget above 100% goes only to verified addresses.**
  Never on the request path; unchecked claims keep the browser limit. Guide: [docs/bot-budgets.md](docs/bot-budgets.md#verified-search-engines).
  ([#2591](https://github.com/The-Verscienta/kiln_cms/pull/2591) · [long form](docs/changelog/v1.9.0.md#verified-search-bots))

- **Platform admins can invite someone with no account to a site by email: Team → Add or invite, with Pending invitations to resend or revoke.**
  Links last 7 days and work on invite-only sites; an unconfirmed account is now invited, not added. Guide: [docs/account-administration.md](docs/account-administration.md#invite-someone-to-a-site).
  ([#2448](https://github.com/The-Verscienta/kiln_cms/pull/2448) · [long form](docs/changelog/v1.9.0.md#team-invitations))

- **The single-revision API read carries `changed_custom_fields`, the sorted keys of the custom fields that write changed.**
  Additive: `changed_fields` still says `custom_fields`; no migration.
  ([#2353](https://github.com/The-Verscienta/kiln_cms/issues/2353) · [long form](docs/changelog/v1.9.0.md#revisions-changed-custom-fields))

- **Admins get a security log: who signed in, was locked out, or changed a second factor, passkey, role, API key or sign-in setting, and from where.**
  At `/editor/security-log`, with filters, CSV download and a per-site retention window (default 365 days). Guide: [docs/security-events.md](docs/security-events.md).
  ([#2441](https://github.com/The-Verscienta/kiln_cms/pull/2441) · [long form](docs/changelog/v1.9.0.md#security-log))

- **Export and import custom-field definitions between environments: `mix kiln.fields.export` / `mix kiln.fields.import`, release `rpc` functions and an admin download at `/editor/fields/export.json`.**
  One versioned JSON file carries every field attribute, link fields, group sub-fields and dynamic types; the import prints a diff, dry-runs in a rolled-back transaction, applies all-or-nothing, is idempotent, and blocks changes that drop stored values unless `--allow-data-loss`. Admin only; no migration, no DDL.
  ([#2288](https://github.com/The-Verscienta/kiln_cms/issues/2288) · [long form](docs/changelog/v1.9.0.md#field-definition-sync))

- **In-app media backups are split into independent `tar.gz` parts with SHA-256 sidecars, a Resume button for failed runs, and a multi-part `restore.sh media`.**
  Settings `BACKUP_MEDIA_PART_MB` and `BACKUP_MEDIA_EXCLUDE`; no migration.
  ([#2218](https://github.com/The-Verscienta/kiln_cms/issues/2218) · [long form](docs/changelog/v1.9.0.md#backup-media-parts))

- **Roles and members can be granted individual custom fields, and private custom fields can be hidden from some editors.**
  New `custom_fields.<name>` grant keys and a `field_read_grants` axis; set both on `/editor/team`. Guide: [docs/granular-rbac.md](docs/granular-rbac.md#per-custom-field-grants-and-read-restrictions).
  ([#2413](https://github.com/The-Verscienta/kiln_cms/issues/2413) · [long form](docs/changelog/v1.9.0.md#custom-field-grants))

- **Backups gains a History of every attempt, app- and cron-made, with verified state and whether files are still on disk.**
  Platform admins, at `/editor/backups`; no new settings.
  ([#2217](https://github.com/The-Verscienta/kiln_cms/issues/2217) · [long form](docs/changelog/v1.9.0.md#backup-history))

- **Site admins can block an IP address or range at `/editor/ip-blocks` ("Blocked addresses"): an empty 403 on dynamic routes and sockets.
  Static assets and `/uploads` are not covered; behind a proxy set `TRUSTED_PROXIES` first.
  If an admin blocks their own network, `bin/kiln_cms rpc 'KilnCMS.Release.ip_blocks(remove: true)'` lifts the blocks.**
  ([#2242](https://github.com/The-Verscienta/kiln_cms/issues/2242) · [long form](docs/changelog/v1.9.0.md#ip-block-rules))

- **Custom fields can be shown or required only when another field has a given value (Conditions in `/editor/fields`).**
  Hidden values are kept and still served by the API; new `visible_when` / `required_when` attributes; additive migration, nothing else to run.
  ([#2405](https://github.com/The-Verscienta/kiln_cms/issues/2405) · [long form](docs/changelog/v1.9.0.md#conditional-custom-fields))

- **A custom field can default to today, now, the creating user, the site locale or another field (Default comes from in `/editor/fields`).**
  Create-only, a supplied value wins; new `default_source` / `default_field` attributes; additive migration, nothing else to run.
  ([#2286](https://github.com/The-Verscienta/kiln_cms/issues/2286) · [long form](docs/changelog/v1.9.0.md#dynamic-field-defaults))

- **Admins choose what happens to a breached password at Configure → Sign-in & access → Password policy: off, warn (default) or block for administrators.**
  Checked on register, change, reset and first-run setup, by k-anonymity.
  ([#2240](https://github.com/The-Verscienta/kiln_cms/issues/2240) · [long form](docs/changelog/v1.9.0.md#breached-password-check))

- **Admins can constrain a custom field: `min`/`max`, length, a whole-value `pattern`, or `unique`, enforced on every write path.**
  Set in `/editor/fields` or via the `validation` attribute; stored values are grandfathered. Audit with `mix kiln.fields.duplicates`.
  ([#2406](https://github.com/The-Verscienta/kiln_cms/pull/2406) · [long form](docs/changelog/v1.9.0.md#field-validation))

- **Admins can replace a webhook's signing secret with Rotate secret on `/editor/webhooks`; it works even when the old secret is unreadable.**
  ([#2347](https://github.com/The-Verscienta/kiln_cms/issues/2347) · [long form](docs/changelog/v1.9.0.md#webhook-rotate-secret))

- **Six built-in custom field types check and tidy a value: `:email`, `:telephone` (E.164), `:color`, `:slug`, `:time` and `:json`.**
  Those six names are now reserved: rename an overlay or plugin type that uses one (`mix kiln.plugins.doctor` fails).
  ([#2411](https://github.com/The-Verscienta/kiln_cms/issues/2411) · [long form](docs/changelog/v1.9.0.md#builtin-format-field-types))

- **Three more built-in custom field types: `:range` (two numbers or two dates), `:key_value` (ordered `key=value` pairs) and `:link` (URL, label, target, rel).**
  Names reserved; stored as JSON, filterable only for "Empty or not", not sortable. Plugin `input_parts` may now declare a select part.
  ([#2278](https://github.com/The-Verscienta/kiln_cms/issues/2278) · [long form](docs/changelog/v1.9.0.md#builtin-composite-field-types))

- **`custom_filter` takes `_or` / `_and` / `_not` groups, a custom sort may come before a built-in one, and sorting by a reference or media field says why it is refused.**
  `filter[or][0][price][gt]=100&filter[or][1][title]=Sale` now works, and `sort=price,title` is one combined order instead of a `400`. Additive; no migration or index.
  ([#2355](https://github.com/The-Verscienta/kiln_cms/issues/2355) · [#2356](https://github.com/The-Verscienta/kiln_cms/issues/2356) · [#2354](https://github.com/The-Verscienta/kiln_cms/issues/2354) · [long form](docs/changelog/v1.9.0.md#custom-field-groups-and-mixed-sort))

- **GraphQL `customWhere` filters custom fields with typed operators: `customWhere: [{name: "price", float: {gt: 10}}]`.**
  A wrong operand type is a schema error; `contains` and `startsWith` (case-insensitive, literal) also work in `customFilter`.
  ([#2290](https://github.com/The-Verscienta/kiln_cms/issues/2290) · [long form](docs/changelog/v1.9.0.md#graphql-custom-where))

- **Admins can move one document to the trash from the content list's row menu or the editor's Settings tab.**
  Same soft delete as bulk Delete; pending autosave edits are saved first. Guide: [docs/trash.md](docs/trash.md).
  ([#2333](https://github.com/The-Verscienta/kiln_cms/pull/2333) · [long form](docs/changelog/v1.9.0.md#move-to-trash-in-editor))

- **The content list can show up to four custom fields on each row; pick them under Columns once one content type is listed.**
  Remembered per person, site and type; additive migration, nothing to run.
  ([long form](docs/changelog/v1.9.0.md#content-list-field-columns))

- **The content list can be filtered by up to four custom-field conditions and sorted by one field once one content type is listed; the count reads "1000+" past 1000.**
  Saved views keep them and flag a field that no longer applies; no migration.
  ([#2293](https://github.com/The-Verscienta/kiln_cms/issues/2293) · [long form](docs/changelog/v1.9.0.md#content-list-field-filter-sort))

- **Editors can download the content list as CSV or JSON from a new Export menu, or only the ticked rows with Export selected.**
  Up to 10,000 rows, the saved list columns, private fields only if ticked; no migration.
  ([#2376](https://github.com/The-Verscienta/kiln_cms/issues/2376) · [long form](docs/changelog/v1.9.0.md#content-list-export))

- **`custom_filter` equality, `in` and list membership use a new GIN index on `custom_fields`: a selective filter on 100,000 rows drops from about 40 ms to about 3 ms.**
  Range, `not_eq`, `ilike`, `null` and `custom_sort` are unchanged.
  ([#2321](https://github.com/The-Verscienta/kiln_cms/pull/2321) · [long form](docs/changelog/v1.9.0.md#custom-field-indexes))

- **Custom fields can be filtered and sorted by bare name (`filter[price]`, `sort=title,price`), and `custom_sort` now works on search routes.**
  ([#2292](https://github.com/The-Verscienta/kiln_cms/issues/2292) · [long form](docs/changelog/v1.9.0.md#custom-field-native-filter-sort))

- **Opt-in `KILN_API_REJECT_INVALID_BEARER=true` answers 401 for an unverifiable bearer token on the API
  instead of serving anonymous data; the default flips on in the next release.**
  ([#2161](https://github.com/The-Verscienta/kiln_cms/issues/2161) · [long form](docs/changelog/v1.9.0.md#reject-invalid-bearer))

- **Change severity: an edit to a safety-relevant field of published content is recorded as critical, notable or routine on its own version.**
  The editor asks before publishing; API writes default to notable; read back as `latest_edit_severity` / `latest_edit_at`.
  ([long form](docs/changelog/v1.9.0.md#change-severity))

- **Read-only SQL views of published content for BI tools: the `kiln_reporting_v1` schema, with a read-only role from `mix kiln.reporting.sql`.**
  Allowlisted custom fields, wide and one-row-per-field; no typed columns yet. Guide: [docs/reporting.md](docs/reporting.md).
  ([long form](docs/changelog/v1.9.0.md#reporting-views))

- **Plugins can mount plain-Plug endpoints (webhooks, JSON, feeds) with `plug_routes/0`, new in `kiln_plugin` 1.4.**
  No session or CSRF check, raw body kept for HMACs, own 300/min rate limit; `mix kiln.plugins.doctor` checks paths.
  ([#2272](https://github.com/The-Verscienta/kiln_cms/issues/2272) · [long form](docs/changelog/v1.9.0.md#plugin-plug-routes))

- **GraphQL reads admin-defined custom fields typed by kind (`customFloat(name:)`, `fields(names:)`), and `GET /api/schema?format=typescript-graphql` exports ready fragments and types; `swift-graphql` and `kotlin-graphql` do the same for native apps.**
  ([#2361](https://github.com/The-Verscienta/kiln_cms/pull/2361) · [long form](docs/changelog/v1.9.0.md#graphql-typed-custom-fields))

- **Drafts-only API keys (`access: draft_write`): a headless service can create and edit its own drafts
  and never publish, delete or touch live content. Drafts record the key and an optional `X-Kiln-On-Behalf-Of` label.**
  ([#2273](https://github.com/The-Verscienta/kiln_cms/issues/2273) · [long form](docs/changelog/v1.9.0.md#draft-write-api-keys))

- **Drafts-only keys can rotate themselves: an admin sets a window at mint, and until then `POST /api/keys/rotate`
  swaps the key for an identical fresh one and revokes the old. Reusing a rotated-away key burns the chain.**
  ([#2273](https://github.com/The-Verscienta/kiln_cms/issues/2273) · [long form](docs/changelog/v1.9.0.md#draft-write-key-rotation))

- **`config :kiln_cms, :i18n, block_fields:` makes core image/video/audio block fields shared or
  fallback across locales; the editor locks them on translations.**
  ([long form](docs/changelog/v1.9.0.md#block-field-localization-config))

- **Per-document `noindex` / `nofollow` (with per-type defaults for new documents): sent as
  `<meta name="robots">` and `x-robots-tag`, carried in versions, copies and the API, left out
  of sitemap, news sitemap, llms.txt and feeds, with an advisory for a menu-linked noindex page.**
  ([#2256](https://github.com/The-Verscienta/kiln_cms/issues/2256) · [long form](docs/changelog/v1.9.0.md#robots-flags))

### Changed

- **A `:range` field's JSON Schema now refuses mixed and empty ranges, as saves already did, and generated TypeScript (`kiln-types` too) types it `{ max?: number; min?: number } | { max?: string; min?: string } | null`.** Code that writes a mixed-bound value of the regenerated type stops compiling; Swift and Kotlin output is unchanged.
  ([#2548](https://github.com/The-Verscienta/kiln_cms/issues/2548) · [long form](docs/changelog/v1.9.0.md#range-schema-same-kind-bounds))

- **While a backup runs, a request folds into the queued one only when it is the same kind: Back up now into a queued fresh backup, Resume into a queued resume of the same backup. Any other request is refused with "Try again once the queue clears", and the queue is left as it was.**
  ([#2540](https://github.com/The-Verscienta/kiln_cms/issues/2540) · [long form](docs/changelog/v1.9.0.md#backup-fold-like-into-like))

- **An in-app backup with `BACKUP_RCLONE_REMOTE` set and no `rclone` in the
  image now fails (Run log and run error say so) instead of skipping the
  off-site copy; the Backups page's “Where backups go” says so ahead of time.**
  ([#2482](https://github.com/The-Verscienta/kiln_cms/issues/2482))

- **Search engines whose address DNS has verified now get 200% of the `:delivery` limit by default (600 requests a minute per address instead of 300); unverified claims stay at the browser limit, and with `KILN_CRAWLER_VERIFICATION=false` the default stays 100%. Set `KILN_BOT_BUDGET_SEARCH_ENGINE_PERCENT=100` to go back.**
  ([#2587](https://github.com/The-Verscienta/kiln_cms/issues/2587) · [long form](docs/changelog/v1.9.0.md#verified-search-engine-default))

- **Release images no longer ship `priv/static/images/logo-lockup.png` (234 KB),
  which nothing in Kiln referenced. An overlay that linked
  `/images/logo-lockup.png` must ship its own copy.**
  ([#2401](https://github.com/The-Verscienta/kiln_cms/issues/2401))

- **A custom-field range filter (`gt`, `gte`, `lt`, `lte`) no longer matches a record whose stored value is a JSON `null`, array or object.**
  They compare as "no value", as `custom_sort` already read them; before, JSON ordering made an array greater than every number. Only rows whose field was retyped or written off-type are affected.
  ([#2359](https://github.com/The-Verscienta/kiln_cms/issues/2359) · [#2551](https://github.com/The-Verscienta/kiln_cms/pull/2551) · [long form](docs/changelog/v1.9.0.md#custom-field-range-index-changed))

- **The smart 404 guard no longer exempts link-preview fetchers or Slurp from its miss threshold, and exempts a search-engine claim only until DNS proves it false.**
  ([#2591](https://github.com/The-Verscienta/kiln_cms/pull/2591) · [long form](docs/changelog/v1.9.0.md#scanner-guard-exemption-narrowed))

- **`kiln_cms_delivery_client_class_count`'s `class` is now the class charged: `class="empty"` includes search-engine claims proven false by DNS.**
  ([#2591](https://github.com/The-Verscienta/kiln_cms/pull/2591) · [long form](docs/changelog/v1.9.0.md#client-class-is-charged-class))

- **Every update action on a content resource, an overlay's own included, refuses a trashed row with `StaleRecord`; only `:restore`, `:clear_reference_target`, `:convert_custom_field` and `:resnapshot_media` are exempt.**
  ([#2528](https://github.com/The-Verscienta/kiln_cms/pull/2528) · [long form](docs/changelog/v1.9.0.md#trashed-row-update-actions-refuse))

- **Erasing an account also deletes its Web Push subscriptions, its private saved views and the notifications addressed to it, and now always clears its audiences.**
  ([#2527](https://github.com/The-Verscienta/kiln_cms/pull/2527) · [long form](docs/changelog/v1.9.0.md#erasure-deletes-more))

- **Lists of strings and multiple selects now take `has`, `has_all`, `has_none` and `count` in `custom_filter`, and read a bare value stored before the field became a list as a one-item list (`eq` matches it, `not_eq` leaves it out).**
  `has_none` matches a record with no value; `not_eq` does not. An unsupported operator's `400` now lists the supported ones.
  ([#2497](https://github.com/The-Verscienta/kiln_cms/issues/2497) · [long form](docs/changelog/v1.9.0.md#scalar-list-filters-changed))

- **Single sign-on, Sessions, Password policy, Blocked addresses and Bot budgets moved to a new Configure → Sign-in & access section; their addresses are unchanged.**
  ([#2248](https://github.com/The-Verscienta/kiln_cms/issues/2248) · [long form](docs/changelog/v1.9.0.md#console-sign-in-access-section))

- **Backup retention keeps the newest good backup of each component, honours `kiln-<stamp>.keep` recovery points, ages a stamp's dump and media separately, and deletes nothing when it can't read what it needs.**
  `BACKUP_KEEP_DAYS` unchanged; no migration. Local disk use may grow by up to two backups per component, plus pinned ones.
  ([#2219](https://github.com/The-Verscienta/kiln_cms/issues/2219) · [long form](docs/changelog/v1.9.0.md#backup-retention-by-component))

- **The signed-out home page and the default logo ship right-sized images: page image weight drops from about 1,030 KB to about 100 KB (WebP).**
  ([#2165](https://github.com/The-Verscienta/kiln_cms/issues/2165) · [long form](docs/changelog/v1.9.0.md#public-image-weight))

- **The console sidebar and the thin page shell render the built-in logo at its small size too, instead of the 95 KB 278x379 original.**
  A custom `logo_url` is still a plain `<img>`. The `KilnCMSWeb.Layouts.brand_logo` helper is removed; use `Layouts.brand_mark/1`.
  ([#2400](https://github.com/The-Verscienta/kiln_cms/issues/2400) · [long form](docs/changelog/v1.9.0.md#console-brand-mark))

- **CSV exports write a negative number as `-5`, not `'-5`; text starting with `=`, `+`, `-` or `@` is still prefixed.**
  Affects any CSV that passes a negative number to `KilnCMSWeb.CSV`; text is unchanged.
  ([#2376](https://github.com/The-Verscienta/kiln_cms/issues/2376) · [long form](docs/changelog/v1.9.0.md#csv-numbers-unguarded))

- **A console page you lack the role for now lands on a 403 `/access-denied` page naming the role it needs, instead of home with a toast; `access-denied` is now a reserved root slug.**
  ([#2143](https://github.com/The-Verscienta/kiln_cms/issues/2143) · [long form](docs/changelog/v1.9.0.md#access-denied-page))

- **Roles on accounts, team and settings lead with the tier that applies now ("Platform:" / "On this site:"), with
  a line saying when a temporary one ends and what follows; "unconfirmed" is now "Email not confirmed", apart from it.**
  ([#2366](https://github.com/The-Verscienta/kiln_cms/pull/2366) · [long form](docs/changelog/v1.9.0.md#effective-role-display))

- **On `/editor/team`, a custom role's or member's content types and field grants are picked from the site's types
  and fields instead of typed as a list and JSON; "No fields" stores `[]`, and unrecognized stored names are kept.**
  ([#2352](https://github.com/The-Verscienta/kiln_cms/pull/2352) · [long form](docs/changelog/v1.9.0.md#team-scope-pickers))

- **Webhook signing secrets on `/editor/webhooks` are masked to their last four characters until an admin clicks Reveal;
  a revealed secret has Copy and Hide, and a new endpoint's secret starts revealed.**
  ([#2349](https://github.com/The-Verscienta/kiln_cms/pull/2349) · [long form](docs/changelog/v1.9.0.md#webhook-secret-masked))

- **Version compare, restore and the publish-conflict panel show custom fields one by one.**
  Restore now previews before it writes; the conflict stays whole-map.
  ([#2294](https://github.com/The-Verscienta/kiln_cms/issues/2294) · [long form](docs/changelog/v1.9.0.md#custom-field-history))

- **Global search on a large catalogue: the alias and compound legs prefilter on stored
  name lexemes, empty names skip the phrase match, and the tag leg runs once per sweep.**
  ([long form](docs/changelog/v1.9.0.md#search-leg-performance))

- **The release image builds without warnings or notices from Kiln's own steps,
  and with ~60 fewer from third-party deps.**
  ([long form](docs/changelog/v1.9.0.md#quiet-image-build))

- **A publish hands its change-feed event to a per-site relay instead of sending to every local subscriber;
  feed telemetry now fires at hand-off. 10k-subscriber publish p99 1.5 s → 143 ms; p95 still ~4× the 0 leg.**
  ([#2327](https://github.com/The-Verscienta/kiln_cms/pull/2327) · [long form](docs/changelog/v1.9.0.md#feed-relay))

- **The Essentials sidebar now says where Forms, Webhooks, API keys and Trash went and how to list them.**
  ([#2144](https://github.com/The-Verscienta/kiln_cms/issues/2144) · [long form](docs/changelog/v1.9.0.md#essentials-hidden-screens-hint))

- **kilncms.dev `/docs` opens with one "Start here": the wedge guide, Editor/Developer/Operator reading paths, then site search;
  maintainer pages move to a last "Contributing to Kiln" section. chain-fold-order leaves the site; seven guides are retitled.**
  ([#2456](https://github.com/The-Verscienta/kiln_cms/pull/2456) · [long form](docs/changelog/v1.9.0.md#docs-index-role-tracks))

- **New guide "The editorial workflow": draft → review → publish in eight annotated screenshots, with a role table a test checks against the policies.
  It leads the Editor track; two home-page cards link to it; kilncms.dev publishes guide screenshots as media items.**
  ([#2459](https://github.com/The-Verscienta/kiln_cms/pull/2459) · [long form](docs/changelog/v1.9.0.md#editorial-workflow-guide))

### Fixed

- **The public header's brand link keeps the reader's language: `/fr/home` under `/fr/`, which now serves the stock front page in French when the site has no published Home page, instead of `/`, the default language's home.**
  ([#2636](https://github.com/The-Verscienta/kiln_cms/issues/2636) · [long form](docs/changelog/v1.9.0.md#brand-link-keeps-locale))

- **A regional locale with no catalog of its own (`fr-CA` when only `fr` ships) now shows its language's chrome instead of English under `<html lang="fr-CA">`; a missing message falls back `fr-CA` → `fr_CA` → `fr` → English.**
  ([#2637](https://github.com/The-Verscienta/kiln_cms/issues/2637) · [long form](docs/changelog/v1.9.0.md#regional-locale-chrome))

- **A valid `kiln_` API key is accepted when it is not the first `Authorization` value or is sent under a lower- or mixed-case scheme (`bearer kiln_…`); it was answered `401 invalid_token` as if it were a stale JWT. When several values carry a key, the first decides.**
  ([#2633](https://github.com/The-Verscienta/kiln_cms/issues/2633) · [long form](docs/changelog/v1.9.0.md#api-key-any-authorization-value))

- **A failed in-app backup no longer appears twice in Backups History, the second copy a second later: both backup paths write the run's `"stamp"` into `manifest.json` (an additive key), and the importer keys a failure manifest by it.**
  ([#2700](https://github.com/The-Verscienta/kiln_cms/pull/2700) · [long form](docs/changelog/v1.9.0.md#backup-failure-manifest-stamp))

- **A category-scoped `/search?category=<slug>` now stays scoped: the search form, the "did you mean" link and the language links keep the category, and the page says what it searches with a "Search everything" link. kilncms.dev's /docs links to a docs-only search this way.**
  ([#2457](https://github.com/The-Verscienta/kiln_cms/issues/2457) · [long form](docs/changelog/v1.9.0.md#scoped-search-keeps-category))

- **A custom field of a type this release doesn't know (a newer release's, after a rollback, or a removed plugin's) no longer breaks the Fields screen, the editor, saves and delivery: it is hidden, records keep its values, and Fields lists it under "Fields of an unknown type" with a Delete.**
  ([#2670](https://github.com/The-Verscienta/kiln_cms/pull/2670) · [long form](docs/changelog/v1.9.0.md#unknown-field-type-rollback))

- **The `/access-denied` page no longer tells a signed-in account with no role on the site that it is signed in as viewer; it says the account has no role there and offers Sign out.**
  ([#2372](https://github.com/The-Verscienta/kiln_cms/issues/2372) · [long form](docs/changelog/v1.9.0.md#access-denied-no-role))

- **The Essentials sidebar hint now lists the screens it names the way each
  language does: "Forms, Webhooks, API keys and Trash" in English, "… y
  Papelera" in Spanish, "… et Corbeille" in French, instead of a bare comma
  list. A single screen reads "is under Configure".**
  ([#2379](https://github.com/The-Verscienta/kiln_cms/issues/2379))

- **The editor can start a new document of a type with a required custom field
  that has no default; it used to fail with "Couldn't create the draft" and log
  nothing. The field starts blank, the first save asks for it, and the
  refused-create path now logs its error.**
  ([#2651](https://github.com/The-Verscienta/kiln_cms/issues/2651) · [long form](docs/changelog/v1.9.0.md#the-editor-can-start-a-new-document-of-a-type-with-a-required-custom-field-that))

- **The `401` for an unverifiable bearer token now matches the scheme case-insensitively and treats a bare `Bearer` as invalid, on every `Authorization` value; the response is `private, no-store` with `Vary: Authorization`, and `/gql` answers in GraphQL's error shape (`extensions.code: "unauthenticated"`, plus `code: "invalid_token"`) while `/api` keeps `invalid_token`. A lower-case `bearer <jwt>`, which used to be served as anonymous, is now a `401`.**
  ([#2318](https://github.com/The-Verscienta/kiln_cms/issues/2318) · [long form](docs/changelog/v1.9.0.md#bearer-401-hardening))

- **A visitor's session language no longer reaches shared caches: unprefixed public pages, the blog and event indexes, `index.json`, the stock home and form pages and embeds were cached `public` in whichever language the first visitor's session chose.**
  ([#2646](https://github.com/The-Verscienta/kiln_cms/pull/2646) · [long form](docs/changelog/v1.9.0.md#public-delivery-session-locale-leak))

- **`mix kiln.fields.convert` and `mix kiln.media.resnapshot` now also process trashed documents, without firing them, so a document restored after a contract release has the new shape. A trashed record that fails is reported as `(trashed)` and blocks nothing; re-run both right before the contract release.**
  ([#2622](https://github.com/The-Verscienta/kiln_cms/pull/2622) · [long form](docs/changelog/v1.9.0.md#contract-backfills-reach-trash))

- **Field locks (collaborative editing): a field its holder leaves while a takeover waits on their save now stays theirs until that save lands, then goes to the taker, so a third editor can no longer grab it and then lose it, unsaved, when the takeover went through.**
  ([#2619](https://github.com/The-Verscienta/kiln_cms/pull/2619) · [long form](docs/changelog/v1.9.0.md#field-lock-release-mid-flush))

- **Restoring a version from a copy someone has since saved or published is now refused (editor: the conflict banner; API: `409`, or `404` if trashed), instead of reporting success and writing nothing or skipping the claim and alt-text gates.**
  ([#2616](https://github.com/The-Verscienta/kiln_cms/pull/2616) · [long form](docs/changelog/v1.9.0.md#restore-refuses-stale-copy))

- **A save from a tab opened before a version restore no longer silently writes the old text back over it; a restore now increments `lock_version`, so that tab gets the conflict banner.**
  ([#2616](https://github.com/The-Verscienta/kiln_cms/pull/2616) · [long form](docs/changelog/v1.9.0.md#restore-bumps-lock-version))

- **Permanently deleting a trashed page, post, entry or media file that someone else had restored in the meantime no longer hard-deletes the live record, with no `deleted` webhook and no artifact cleanup. `:purge` now takes only a trashed row.**
  The Trash page now says when someone else restored or permanently deleted an item and reloads the list. Code that purges a live record must trash it first.
  ([#2609](https://github.com/The-Verscienta/kiln_cms/pull/2609) · [long form](docs/changelog/v1.9.0.md#purge-refuses-restored-rows))

- **An applicant waiting for approval who hasn't confirmed their address is now told on `/account` to confirm first, by resetting their password or following the confirmation link; a magic-link sign-in never confirmed an address, and the setting that claimed it did is gone.**
  ([#2608](https://github.com/The-Verscienta/kiln_cms/pull/2608) · [long form](docs/changelog/v1.9.0.md#unconfirmed-applicant-confirm-first))

- **A security event type or notification event written by a newer release no longer breaks the security log, its CSV export, account erasure, the notification bell, the inbox or mark-all-read on an older one; the log shows "Unrecognized event (name)".**
  No migration. Columns that will gain values must switch to `KilnCMS.Types.KnownAtom` a release first ([releasing.md](docs/releasing.md#new-values-in-an-atom-column)).
  ([#2606](https://github.com/The-Verscienta/kiln_cms/pull/2606) · [long form](docs/changelog/v1.9.0.md#unknown-atom-values-load))

- **A media edit, a content-type promotion, a portability import, a bulk media action, the delivery-cache flush or the cache's 10k-entry eviction no longer moves a site's `<head>` and menus tokens back, which could answer `304` with an old `<head>` or navigation.**
  An unsaved site's `ETag` now differs per node and per restart until its next settings save: extra `200`s, never a stale `304`.
  ([#2601](https://github.com/The-Verscienta/kiln_cms/pull/2601) · [long form](docs/changelog/v1.9.0.md#generation-tokens-survive-clears))

- **A refused workflow action now says why: "Only an admin …" only to an editor (publish, unpublish, archive: where only admins publish; return: any site), "You can't edit this content type." to an editor scoped away from the type (never for the trash), the plain sentence to everyone else.**
  ([#2600](https://github.com/The-Verscienta/kiln_cms/pull/2600) · [long form](docs/changelog/v1.9.0.md#refusal-wording-names-the-reason))

- **Kiln's own text inside a content page's article (form and sign-up labels and messages, byline and date, the verification widget, an untitled embed's title) now follows the article's `lang`, not the visitor's.**
  On a multilingual site form and sign-up blocks post to `/<locale>/forms/<slug>` and `/<locale>/newsletter/subscribe`, default locale included; select them by class, not `action`.
  ([#2598](https://github.com/The-Verscienta/kiln_cms/pull/2598) · [long form](docs/changelog/v1.9.0.md#block-strings-follow-page-locale))

- **A re-fire or a deploy that changes rendered markup is no longer answered `304` to a client holding the old copy: a fired artifact's `ETag` is now a digest of the body served, and a Kiln-rendered page's names the running build.**
  ([#2583](https://github.com/The-Verscienta/kiln_cms/pull/2583) · [long form](docs/changelog/v1.9.0.md#render-etags))

- **Accepting an invitation raises a lower membership on the site to the invited tier (never lowers one) and the page says which happened; changing a member's tier or removing them retires their pending invitation.**
  ([#2573](https://github.com/The-Verscienta/kiln_cms/pull/2573) · [long form](docs/changelog/v1.9.0.md#invitation-raises-lower-membership))

- **Field locks: an idle or takeover-flush timeout that fires just as it is reset is now ignored. Two narrow races: a keystroke at the idle limit lost the field, and a stale flush timeout granted the next takeover unflushed.**
  ([#2556](https://github.com/The-Verscienta/kiln_cms/pull/2556) · [long form](docs/changelog/v1.9.0.md#field-lock-stale-timers))

- **A form's CSV export keeps values stored under a renamed or removed field's old machine name, in a column headed `<key> (renamed or removed)`; forms never renamed export the same columns as before.**
  ([#2555](https://github.com/The-Verscienta/kiln_cms/pull/2555) · [long form](docs/changelog/v1.9.0.md#form-export-renamed-field-keys))

- **Renaming a form field rewrites its `[field:<old>]` tokens in the autoresponder's subject and body, and a field the enabled autoresponder uses can no longer be deleted until the token is removed.**
  ([#2560](https://github.com/The-Verscienta/kiln_cms/pull/2560) · [long form](docs/changelog/v1.9.0.md#autoresponder-tokens-follow-rename))

- **The range and link editor inputs now carry translatable help lines, and a field type's input part may declare a `help:` string.**
  Range says both bounds are the same kind; link lists the allowed `rel` tokens. A hostile link address over JSON:API HTTP, the Kotlin golden and dialyzer are verified.
  ([#2435](https://github.com/The-Verscienta/kiln_cms/issues/2435) · [long form](docs/changelog/v1.9.0.md#composite-field-part-help))

- **A document in the trash takes no more writes: an editor, API client or job still holding it is refused, so no `updated`, `unpublished` or `archived` follows `deleted`.**
  Open editors keep the unsaved text and say it was trashed; a second trash or restore is refused.
  ([#2528](https://github.com/The-Verscienta/kiln_cms/pull/2528) · [long form](docs/changelog/v1.9.0.md#trashed-row-updates-refused))

- **A webhook delivery whose endpoint was deleted shows its URL marked "(deleted endpoint)" and no Redeliver button, and a stale click says the endpoint was deleted.**
  ([#2524](https://github.com/The-Verscienta/kiln_cms/pull/2524) · [long form](docs/changelog/v1.9.0.md#redeliver-deleted-endpoint))

- **A single scalar custom field sent a list keeps its first item: a single URL field sent two URLs no longer stores them run together.**
  ([#2497](https://github.com/The-Verscienta/kiln_cms/issues/2497) · [long form](docs/changelog/v1.9.0.md#single-field-handed-a-list))

- **The content editor ignores list, gallery and repeating-group edits on a field the editor's field grant leaves read-only.**
  ([#2497](https://github.com/The-Verscienta/kiln_cms/issues/2497) · [long form](docs/changelog/v1.9.0.md#read-only-list-events))

- **Three dead links in the docs now resolve (the `KilnCMS.Keys` link in
  Memberships and Ghost's schema in both comparison pages), and a docs test
  refuses relative `.html` links.**
  ([#2167](https://github.com/The-Verscienta/kiln_cms/issues/2167))

- **The sign-in, register and reset pages now have a header landmark, one `h1`, and `autocomplete` on their email and password boxes.**
  ([#2162](https://github.com/The-Verscienta/kiln_cms/issues/2162) · [long form](docs/changelog/v1.9.0.md#auth-pages-landmarks-autocomplete))

- **The first-run setup page's logo row is now a header landmark, and the invite-only sign-in page is tested for one `h1`, one header and one main.**
  ([#2390](https://github.com/The-Verscienta/kiln_cms/issues/2390) · [long form](docs/changelog/v1.9.0.md#setup-header-invite-only-landmarks))

- **`custom_sort` ranks a stored JSON `null`, array or object as no value (last in either direction), and page 2 of a keyset-paged sort no longer fails on one.**
  ([#2293](https://github.com/The-Verscienta/kiln_cms/issues/2293) · [long form](docs/changelog/v1.9.0.md#custom-sort-json-null-last))

- **Renaming a form field now saves on Enter or Save, keeps a refused name on screen with its error, and shows
  machine names on the canvas; the Entries tab groups old keys under "From a renamed or removed field".**
  ([#2346](https://github.com/The-Verscienta/kiln_cms/pull/2346) · [long form](docs/changelog/v1.9.0.md#form-field-rename))

- **`/forms/<slug>`, the address the form builder shows, now serves the active form as a page in the
  site's layout (it was a 404); the builder and forms list link it. Content at that address still wins.**
  ([#2341](https://github.com/The-Verscienta/kiln_cms/pull/2341) · [long form](docs/changelog/v1.9.0.md#public-form-page))

- **A webhook's Delete is now a labelled button on every endpoint's row (it was an easy-to-miss trash icon),
  and the edit form has Delete webhook too.** The confirm says queued deliveries won't be sent and history is kept.
  ([#2328](https://github.com/The-Verscienta/kiln_cms/pull/2328) · [long form](docs/changelog/v1.9.0.md#webhook-delete-labelled))

- **Editing a nested column block on a freshly opened page no longer crashes the editor.**
  Adding, removing, reordering or editing a column child before the first form change raised
  in `AshPhoenix.Form`; the editor now builds the block list from the form's current values.
  ([long form](docs/changelog/v1.9.0.md#columns-child-fresh-form))

- **Global search's compound leg (`huang qi`, `xiao yao san`) is about 3× cheaper per candidate name: variant
  tsvectors and span tsqueries are built once per statement, not per row.**
  ([#2367](https://github.com/The-Verscienta/kiln_cms/pull/2367) · [long form](docs/changelog/v1.9.0.md#compound-leg-hoist))

- **Phoenix 1.8.16 with absinthe_phoenix 2.0.6: GraphQL subscription pushes still reach
  WebSocket clients after the bump, which silently dropped every push on absinthe_phoenix 2.0.5.**
  ([#2202](https://github.com/The-Verscienta/kiln_cms/pull/2202) · [long form](docs/changelog/v1.9.0.md#phoenix-1-8-16-subscription-pushes))

- **`KILN_ML=1` builds compile EXLA again: `fine` is held at 0.1.x, since EXLA 1.0.0's NIF
  does not build against fine 0.2.0, which lazy_html 0.1.14 had pulled into the lock.**
  ([#2212](https://github.com/The-Verscienta/kiln_cms/pull/2212) · [#2213](https://github.com/The-Verscienta/kiln_cms/pull/2213) · [long form](docs/changelog/v1.9.0.md#exla-fine-pin))

- **The content list's "New" menu (sites with more than three content types) is a real
  button that reports open/closed to assistive tech.**
  ([#2145](https://github.com/The-Verscienta/kiln_cms/issues/2145) · [long form](docs/changelog/v1.9.0.md#new-menu-button))

- **A phrase list (multiple `:string`) holding a character whose UTF-8 contains
  byte 0x85 (`內`, many other CJK characters) saves again: line splitting reads
  Unicode, not bytes, so the character is no longer cut in two and refused.**
  ([#2214](https://github.com/The-Verscienta/kiln_cms/issues/2214))

- **Muted text on public pages and shared form components is now readable: `text-base-content/70`, 4.5:1 or better on every surface.**
  ([#2163](https://github.com/The-Verscienta/kiln_cms/issues/2163) · [long form](docs/changelog/v1.9.0.md#public-muted-text-contrast))

- **Code blocks take keyboard focus and a name ("Code sample", translated), with a visible focus ring, so the arrow keys can scroll a line wider than the column.**
  ([#2467](https://github.com/The-Verscienta/kiln_cms/pull/2467) · [long form](docs/changelog/v1.9.0.md#focusable-code-blocks))

- **Tables in rich text take keyboard focus and a name ("Scrollable table", translated), with a visible focus ring, so the arrow keys can scroll a table wider than the column.**
  ([#2596](https://github.com/The-Verscienta/kiln_cms/pull/2596) · [long form](docs/changelog/v1.9.0.md#scrollable-tables))

### Security

- **A public page a CDN or browser may cache (`cache-control: public`) no longer carries the visitor's CSRF token or anything from their session, and no longer sets a session cookie (#2630).**
  ([#2630](https://github.com/The-Verscienta/kiln_cms/issues/2630) · [long form](docs/changelog/v1.9.0.md#shared-cache-session-free))

- **A connection-string `BACKUP_RCLONE_REMOTE` no longer puts its credentials in `rclone`'s arguments; they go to that `rclone` process as `RCLONE_CONFIG_*` variables (#2690).**
  ([#2690](https://github.com/The-Verscienta/kiln_cms/issues/2690) · [long form](docs/changelog/v1.9.0.md#rclone-remote-argv-credentials))

- **Accepting an invitation over an unconfirmed account now also removes its two-step verification, passkeys, identity-provider links and push devices, and revokes its API keys (#2453).**
  ([#2593](https://github.com/The-Verscienta/kiln_cms/pull/2593) · [long form](docs/changelog/v1.9.0.md#invitation-takeover-credentials))

- **A stranger who registered someone else's address no longer keeps a way in once the owner confirms, resets or signs in by magic link: the confirmation link now asks for the sign-up password, and a reset or magic-link sign-in on an unconfirmed account removes the earlier password, two-step verification, passkeys, keys and sessions. Erasure clears two-step verification too (#2594).**
  ([#2594](https://github.com/The-Verscienta/kiln_cms/issues/2594) · [long form](docs/changelog/v1.9.0.md#pre-hijack-takeover))

- **Sign-in, reset, magic link, registration, newsletter, SSO and passkey answer a known and an unknown address alike; the per-surface matrix is in the threat model.**
  ([#2430](https://github.com/The-Verscienta/kiln_cms/issues/2430) · [long form](docs/changelog/v1.9.0.md#account-enumeration-audit))

- **ecto 3.14.3 fixes EEF-CVE-2026-118391 (unbounded query cache growth), and
  ash_sql 0.8.7 replaces the retired 0.8.4 (query cache returned wrong rows).**
  ([#2204](https://github.com/The-Verscienta/kiln_cms/pull/2204) · [long form](docs/changelog/v1.9.0.md#ecto-query-cache-advisory))

## [1.8.0] - 2026-11-03

Long form: [docs/changelog/v1.8.0.md](docs/changelog/v1.8.0.md) —
the 1.8.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **The upgrade migration rewrites `search_vector` on every content row holding
  Chinese characters, adding their bigrams. Nothing to run, overlays included.**
  ([#2179](https://github.com/The-Verscienta/kiln_cms/pull/2179) · [long form](docs/changelog/v1.8.0.md#han-bigrams-upgrade))

- **Run the re-fire sweep after deploying (`mix kiln.refire_all`); overlays first run
  `mix ash.codegen`. Content tables gain `search_weighted`; old rows keep the old weights.**
  ([#2183](https://github.com/The-Verscienta/kiln_cms/pull/2183) · [long form](docs/changelog/v1.8.0.md#field-role-weights-upgrade))

### Added

- **Chinese is searchable inside longer text: `吴茱萸` finds `本方以吴茱萸为君药`, and a query
  that is exactly a record's Chinese name ranks it first (`:han` leg).**
  ([#2179](https://github.com/The-Verscienta/kiln_cms/pull/2179) · [long form](docs/changelog/v1.8.0.md#han-bigrams))

- **Per-site search synonyms and aliases (`/editor/search-synonyms`): equivalent groups and
  one-way rules, applied by `/api/search` (`also_searched`), `/api/ask`, the new `/mcp`
  `search_content` tool and site search alike.** ([long form](docs/changelog/v1.8.0.md#search-synonyms))

- **Search finds a name written spaced or joined differently from the site:
  `huangqi` finds Huang Qi, `xiao yao san` Xiaoyaosan, `SP 9` SP9.**
  ([long form](docs/changelog/v1.8.0.md#compound-names))

- **Search: `explain=1` on `/api/search` (and `explain: true` on `hybrid/3`/`global/2`)
  reports each hit's leg ranks, raw scores, matched terms and coverage.**
  ([#2177](https://github.com/The-Verscienta/kiln_cms/pull/2177) · [long form](docs/changelog/v1.8.0.md#search-explain))

- **Search: an adversarial ranking fixture gates CI, and golden sets gain the
  classes it uses.** ([long form](docs/changelog/v1.8.0.md#search-ranking-fixture))

### Changed

- **Search: keyword ranking weights a record's text by role (title and names `A`, fields `B`/`C`,
  body `D`) and ranks with `ts_rank_cd` plus a phrase score, so an adjacent phrase wins.**
  ([#2183](https://github.com/The-Verscienta/kiln_cms/pull/2183) · [long form](docs/changelog/v1.8.0.md#field-role-weights))

- **Search returns nothing for a query most of whose words are in no record's text or name;
  a word one edit from a name is a typo, and the fuzzy leg retries corrected. `SEARCH_TERM_GATE=false` reverts.**
  ([long form](docs/changelog/v1.8.0.md#term-evidence-gate))

- **README, home page hero and kilncms.dev `/docs` lead with the wedge: content that has to be
  right, everywhere in seconds, provably. A new guide orders the six delivery and governance docs.**
  ([#2197](https://github.com/The-Verscienta/kiln_cms/pull/2197) · [long form](docs/changelog/v1.8.0.md#wedge-positioning))

- **`/developers` curl examples name the site's own URL instead of `<this-site>`, and the page
  links the committed OpenAPI and GraphQL specs where a production build serves neither.**
  ([#2196](https://github.com/The-Verscienta/kiln_cms/pull/2196) · [long form](docs/changelog/v1.8.0.md#developers-page-real-urls))

### Fixed

- **Search: a section with one or two records no longer ranks them first across a
  `global/2` sweep; ranks are taken over every section's candidates together.**
  ([#2176](https://github.com/The-Verscienta/kiln_cms/pull/2176) · [long form](docs/changelog/v1.8.0.md#global-search-ranks))

- **Search: a deploy no longer stalls searches; probes hold traffic until search is warm, and
  each sweep answers within a budget, flagged `partial`, with per-leg `Server-Timing`.**
  ([#2186](https://github.com/The-Verscienta/kiln_cms/pull/2186) · [long form](docs/changelog/v1.8.0.md#search-warmup-and-budget))

- **A plugin field type no longer breaks page renders in dev or `mix run` (`cannot load "money"`);
  the field-type registry loads at boot. Releases were unaffected.**
  ([#2200](https://github.com/The-Verscienta/kiln_cms/pull/2200) · [long form](docs/changelog/v1.8.0.md#field-type-atoms-at-boot))

### Security

- **phoenix_html 4.4.0, ssl_verify_fun 1.1.9 and jsv 0.26.2 fix three of
  the advisories published 2026-10-30 and 2026-10-31.**
  ([#2174](https://github.com/The-Verscienta/kiln_cms/pull/2174) · [long form](docs/changelog/v1.8.0.md#html-tls-jsv-advisories))

- **ash_authentication 5.0 and ash_authentication_phoenix 3.0 release candidates
  bring assent 0.3.2 (EEF-CVE-2026-117656, Sign in with Apple; Kiln not exposed).**
  ([#2185](https://github.com/The-Verscienta/kiln_cms/pull/2185) · [long form](docs/changelog/v1.8.0.md#ash-authentication-5-assent))

- **ash_authentication 5.0.0-rc.16 fixes EEF-CVE-2026-119215 (TOTP setup) and
  EEF-CVE-2026-118505 (`brute_force_strategy`); Kiln uses neither, so not exposed.**
  ([#2193](https://github.com/The-Verscienta/kiln_cms/pull/2193) · [long form](docs/changelog/v1.8.0.md#ash-authentication-rc16))

## [1.7.0] - 2026-10-29

Long form: [docs/changelog/v1.7.0.md](docs/changelog/v1.7.0.md) —
the 1.7.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **Overlays: run `mix ash.codegen` for your content types. Every content table
  gains a nullable `path_alias_derived` column; reads fail until it exists.**
  ([#2118](https://github.com/The-Verscienta/kiln_cms/pull/2118) · [long form](docs/changelog/v1.7.0.md#alias-derivation-overlays))

### Breaking

- **`KILN_PROVENANCE_ENABLED` now defaults to `true`: every fire signs, and `/api/provenance/*`
  answers. Set it to `false` to keep 1.6's behaviour; with no key, nothing is refused.**
  ([#2119](https://github.com/The-Verscienta/kiln_cms/pull/2119) · [long form](docs/changelog/v1.7.0.md#provenance-default-upgrade))

### Added

- **`GET /api/provenance/verify/:type/:slug` says whether a published artifact
  is `verified`, `tampered` or `unsigned`, checked against the manifest stored when it fired.**
  ([#2119](https://github.com/The-Verscienta/kiln_cms/pull/2119) · [long form](docs/changelog/v1.7.0.md#provenance-on-by-default))

- **A plain-text field can keep its paragraph breaks: "Keep paragraph breaks"
  delivers `custom_fields_plain.<name>` with `\n\n` between paragraphs.**
  ([#2110](https://github.com/The-Verscienta/kiln_cms/pull/2110) · [long form](docs/changelog/v1.7.0.md#plain-text-breaks))

- **`mix kiln.export.schema --format swift` writes `Codable` models: a struct per
  type, block and group row, and `Block`/`Document` enums that tolerate unknowns.**
  ([#2105](https://github.com/The-Verscienta/kiln_cms/pull/2105) · [long form](docs/changelog/v1.7.0.md#swift-schema-export))

- **`mix kiln.export.schema --format kotlin` writes kotlinx.serialization models: a data
  class per type, block and group row, and `Block`/`Document` interfaces with `Unknown`.**
  ([#2109](https://github.com/The-Verscienta/kiln_cms/pull/2109) · [long form](docs/changelog/v1.7.0.md#kotlin-schema-export))

- **`examples/swiftui-reader`: a SwiftUI app on generated Swift models and a
  `/api/sync` mirror, with `:group` rows, Portable Text and focal-point crops.**
  ([#2124](https://github.com/The-Verscienta/kiln_cms/pull/2124) · [long form](docs/changelog/v1.7.0.md#swiftui-reader))

- **Sections in the Custom fields panel: a field's `section` files it under a
  collapsible heading; only sections already holding values start open.**
  ([#2116](https://github.com/The-Verscienta/kiln_cms/pull/2116) · [long form](docs/changelog/v1.7.0.md#field-sections))

- **`:select` options can carry labels (`option_labels`): editors see
  "Transforming phlegm" while `transforming_phlegm` stays the stored value.**
  ([#2107](https://github.com/The-Verscienta/kiln_cms/pull/2107) · [long form](docs/changelog/v1.7.0.md#option-labels))

- **A `:string` field can hold a list of phrases: one input per item, pasted
  lines split into items, and a `names_record` list names the record by each.**
  ([#2101](https://github.com/The-Verscienta/kiln_cms/pull/2101) · [long form](docs/changelog/v1.7.0.md#string-lists))

- **A `:select` field can hold several terms, in a tag picker; `allow_custom`
  opens its vocabulary. `mix kiln.fields.convert` moves JSON-string lists in.**
  ([#2099](https://github.com/The-Verscienta/kiln_cms/pull/2099) · [long form](docs/changelog/v1.7.0.md#multiple-select))

- **`:text` custom fields get the TipTap editor (bold, italic, links, lists),
  sanitized on write; `format: :plain` keeps the textarea.**
  ([#2099](https://github.com/The-Verscienta/kiln_cms/pull/2099) · [long form](docs/changelog/v1.7.0.md#rich-text-fields))

- **A rich `:text` custom field can also be delivered as Portable Text (`custom_fields_portable`).**
  ([#2103](https://github.com/The-Verscienta/kiln_cms/pull/2103) · [long form](docs/changelog/v1.7.0.md#rich-text-fields-as-portable-text))

- **Field localization can share tags and related content: `localization: [shared: [:tags, :related]]`
  copies the tag set, and links each related target's same-locale variant along the fallback chain.**
  ([#2131](https://github.com/The-Verscienta/kiln_cms/pull/2131) · [long form](docs/changelog/v1.7.0.md#shared-tags-and-related))

### Changed

- **Shared and fallback block fields work inside `columns`: a nested block is copied,
  filled, refused and shown in the editor by its id, as a top-level block is.**
  ([#2129](https://github.com/The-Verscienta/kiln_cms/pull/2129) · [long form](docs/changelog/v1.7.0.md#field-localization-nested-blocks))

- **Generated Swift and Kotlin models keep Portable Text's text:
  `#/$defs/portable_text_block` now declares `style`, `listItem`, `level`,
  `children` and `markDefs`, all optional, the node still open.**
  ([#2126](https://github.com/The-Verscienta/kiln_cms/pull/2126) · [long form](docs/changelog/v1.7.0.md#portable-text-node-keys))

- **Whether a path alias was derived is recorded when it is written, so a move
  rewrites a stale derived path beneath it instead of mistaking it for a pinned one.**
  ([#2118](https://github.com/The-Verscienta/kiln_cms/pull/2118) · [long form](docs/changelog/v1.7.0.md#alias-derivation-recorded))

- **JSON:API `/by-slug/:slug` and GraphQL `*BySlug` no longer require `locale`:
  left out, the walk starts at the site's default locale, as the delivery API
  did.**
  ([#2115](https://github.com/The-Verscienta/kiln_cms/issues/2115))

- **Moving a section in the content tree reads only its subtree (recursive CTE),
  not the whole type: a 10,000-document move peaks at 27 MB, not 180 MB.**
  ([#2117](https://github.com/The-Verscienta/kiln_cms/issues/2117) · [long form](docs/changelog/v1.7.0.md#moving-a-section-in-the-content-tree-reads-only-its-subtree-recursive-cte-not))

- **A bare `GET /api` redirects (302) to `/developers`, the API summary, instead
  of answering 404; every `/api/*` route is unchanged.**
  ([#2114](https://github.com/The-Verscienta/kiln_cms/issues/2114))

- **The schema export states the media snapshot once, as `$defs.media_snapshot`;
  nullable uses are `anyOf: [$ref, null]`, so generated clients get one type.**
  ([#2106](https://github.com/The-Verscienta/kiln_cms/pull/2106) · [long form](docs/changelog/v1.7.0.md#media-snapshot-def))

- **ash_graphql 1.13.0 defaults an omitted `offset` to `0`, replacing Kiln's
  #1883 workaround and fixing offset-paged relationship lists too.**
  ([#1883](https://github.com/The-Verscienta/kiln_cms/issues/1883) · [long form](docs/changelog/v1.7.0.md#ashgraphql-1130-defaults-an-omitted-offset-to-0-replacing-kilns-1883-workaround))

### Fixed

- **Typing in an inline "Insert block here" filter no longer loses the rest of
  the word when an autosave lands.** ([#2173](https://github.com/The-Verscienta/kiln_cms/pull/2173) · [long form](docs/changelog/v1.7.0.md#inserter-filter-autosave))

- **`mix kiln.update` reads a pin's release tag even when an SDK tag shares its
  commit; v1.6.0 also carries `kiln_plugin-v1.3.0`, and read as untagged.**
  ([#2125](https://github.com/The-Verscienta/kiln_cms/issues/2125))

- **The content editor no longer crashes on a fallback custom field that holds a
  value, and an empty one shows the value it inherits as its placeholder.**
  ([#2130](https://github.com/The-Verscienta/kiln_cms/pull/2130) · [long form](docs/changelog/v1.7.0.md#fallback-custom-field-crash))

- **A block moved in the content editor stays moved: autosave no longer puts it
  back.** ([#2132](https://github.com/The-Verscienta/kiln_cms/issues/2132) · [long form](docs/changelog/v1.7.0.md#reorder-snap-back))

- **A bad `page[limit]` on `/api/json` is a 400 naming the parameter, not a
  500.** ([#2171](https://github.com/The-Verscienta/kiln_cms/pull/2171) · [long form](docs/changelog/v1.7.0.md#page-value-500))

- **`/api/search` reads `?query=` as well as `?q=`; /developers now documents
  `?q=`.** ([#2171](https://github.com/The-Verscienta/kiln_cms/pull/2171) · [long form](docs/changelog/v1.7.0.md#search-query-alias))

## [1.6.0] - 2026-10-28

Long form: [docs/changelog/v1.6.0.md](docs/changelog/v1.6.0.md) —
the 1.6.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **Optional: run `mix kiln.media.resnapshot --apply` once after deploying**
  so stored `:media` field values gain dimensions, focal point and variants;
  fired artifacts converge by themselves.
  ([#2040](https://github.com/The-Verscienta/kiln_cms/pull/2040) · [long form](docs/changelog/v1.6.0.md#media-resnapshot-upgrade))

### Added

- **The governance trail shows what readers saw: each publish and withdrawal
  with its approver, CDN purge, each endpoint's delivery, `?as_of=` and chain.**
  ([#2086](https://github.com/The-Verscienta/kiln_cms/pull/2086) · [long form](docs/changelog/v1.6.0.md#governance-what-readers-saw))

- **Public bylines: a `:reference` field can be the page's schema.org `author`
  or `contributor`, on the fired JSON-LD and Kiln's own pages; `ProfilePage`.**
  ([#2087](https://github.com/The-Verscienta/kiln_cms/pull/2087) · [long form](docs/changelog/v1.6.0.md#bylines))

- **A link-field filter can name the connection it means: `[target]=<id>` beside
  the operators asks whether *that* record has the value.**
  ([#2081](https://github.com/The-Verscienta/kiln_cms/pull/2081) · [long form](docs/changelog/v1.6.0.md#link-filter-target))

- **Private custom fields: a value only the site's editors and admins see; and
  a `:user` field type that names a person on the site, always private.**
  ([#2085](https://github.com/The-Verscienta/kiln_cms/pull/2085) · [long form](docs/changelog/v1.6.0.md#private-fields))

- **A type can fire `LiveBlogPosting`: coverage times plus its published
  updates as `liveBlogUpdate`, newest first and capped.**
  ([#2075](https://github.com/The-Verscienta/kiln_cms/pull/2075) · [long form](docs/changelog/v1.6.0.md#live-blog-posting))

- **A Google News sitemap at `/news-sitemap.xml` for `NewsArticle` types:
  the last 48 hours, at most 1,000 URLs, listed from `robots.txt`.**
  ([#2077](https://github.com/The-Verscienta/kiln_cms/pull/2077) · [long form](docs/changelog/v1.6.0.md#news-sitemap))

- **Headless draft mode: a preview token opens its draft on JSON:API and the fired-artifact read.**
  ([#1887](https://github.com/The-Verscienta/kiln_cms/issues/1887) · [long form](docs/changelog/v1.6.0.md#headless-draft-mode))

- **A public change feed, server side: `KilnCMS.Delivery.Feed` publishes
  `published` / `updated` / `withdrawn` per site over PubSub.**
  ([#2069](https://github.com/The-Verscienta/kiln_cms/pull/2069) · [long form](docs/changelog/v1.6.0.md#change-feed-server))

- **`Kiln.SafeFetch` (`kiln_plugin` 1.3): plugins get a covered, SSRF-safe way to fetch a URL they didn't write.**
  ([#2070](https://github.com/The-Verscienta/kiln_cms/pull/2070) · [long form](docs/changelog/v1.6.0.md#plugin-safe-fetch))

- **`mix kiln.fields.convert` moves JSON-in-text values into a `:group` field.**
  ([#2052](https://github.com/The-Verscienta/kiln_cms/pull/2052) · [long form](docs/changelog/v1.6.0.md#fields-convert))

- **Media in delivered content carries dimensions, MIME type, focal point and variants.**
  ([#2040](https://github.com/The-Verscienta/kiln_cms/pull/2040) · [long form](docs/changelog/v1.6.0.md#media-snapshot-for-apps))

- **A `:text` custom field can also be delivered as plain text.**
  ([#2037](https://github.com/The-Verscienta/kiln_cms/pull/2037) · [long form](docs/changelog/v1.6.0.md#a-text-custom-field-can-also-be-delivered-as-plain-text))

- **`?fields=` trims the fired `json` artifact; a guide to Kiln in a native app.**
  ([#2039](https://github.com/The-Verscienta/kiln_cms/pull/2039) · [long form](docs/changelog/v1.6.0.md#fields-trims-the-fired-json-artifact-a-guide-to-kiln-in-a-native-app))

- **A `:group` custom field holds structured rows: one object, or a list of
  them, keyed by typed sub-fields, with every bad key reported by its path.**
  ([#2036](https://github.com/The-Verscienta/kiln_cms/pull/2036) · [long form](docs/changelog/v1.6.0.md#group-custom-field))

- **Group fields are edited in the fields admin and the content editor: sub-fields under the group, rows added, removed and dragged into order.**
  ([#2053](https://github.com/The-Verscienta/kiln_cms/pull/2053) · [long form](docs/changelog/v1.6.0.md#group-field-editor))

- **`KilnCMS.Firing.refire/3`: a covered way for an overlay to re-fire named records, with their dependents, webhooks and CDN purge.**
  ([#2068](https://github.com/The-Verscienta/kiln_cms/pull/2068) · [long form](docs/changelog/v1.6.0.md#overlay-refire))

### Changed

- **Related content comes back in the order the editor set: JSON:API
  `include=related_<type>s`, GraphQL `related<Type>s` and `related_links`.**
  ([#2061](https://github.com/The-Verscienta/kiln_cms/pull/2061) · [#2064](https://github.com/The-Verscienta/kiln_cms/pull/2064) · [long form](docs/changelog/v1.6.0.md#related-links-ordered))

- **A single media custom field is picked from the library drawer, with a
  thumbnail, instead of a dropdown of filenames.**
  ([#2055](https://github.com/The-Verscienta/kiln_cms/pull/2055) · [long form](docs/changelog/v1.6.0.md#single-media-picker))

- **Fired artifacts are gzipped: their `ETag` is now weak (`W/"…"`) and
  `If-None-Match` is compared weakly.**
  ([#2041](https://github.com/The-Verscienta/kiln_cms/pull/2041) · [long form](docs/changelog/v1.6.0.md#fired-artifacts-are-gzipped))

- **The opt-in ML stack (`KILN_ML=1`) moves to Bumblebee 0.8, Axon 0.9 and
  Nx/EXLA 1.0, clearing Axon's type-checker warnings.**
  ([#2067](https://github.com/The-Verscienta/kiln_cms/pull/2067) · [long form](docs/changelog/v1.6.0.md#ml-stack-nx-1))

### Fixed

- **Similar content (near-duplicates, tag suggestions) reads a page's searchable
  custom fields, not only its blocks; a fields-only page is no longer "empty".**
  ([#2096](https://github.com/The-Verscienta/kiln_cms/pull/2096) · [long form](docs/changelog/v1.6.0.md#similar-content-custom-fields))

- **`mix setup` and `mix assets.build` work on macOS 27.2: tailwind 4.3.3, and
  `mix assets.setup` re-signs the binary ad hoc when its signature is invalid.**
  ([#2082](https://github.com/The-Verscienta/kiln_cms/pull/2082) · [long form](docs/changelog/v1.6.0.md#tailwind-macos-resign))

- **`mix setup`, `mix assets.setup` and `mix deps.compile` work on OTP 29.1.1,
  loading the CI/Docker `httpc` header-limit patch into Mix's VM only.**
  ([#2080](https://github.com/The-Verscienta/kiln_cms/pull/2080) · [long form](docs/changelog/v1.6.0.md#httpc-header-limit-local))

- **A release that rolls back no longer announces or notifies what it undid; post-publish broadcasts, notifications, audit anchors and cache busts wait for the release to commit, and content and type cache busts now always run after the commit.**
  ([#2072](https://github.com/The-Verscienta/kiln_cms/pull/2072) · [long form](docs/changelog/v1.6.0.md#after-commit-effects))

- **`KILN_VECTOR_SEARCH_EXACT` / `KILN_HNSW_EF_SEARCH` no longer crash-loop a
  deployment whose compiled config sets the other `vector_scan:` mode.**
  ([#2060](https://github.com/The-Verscienta/kiln_cms/pull/2060) · [long form](docs/changelog/v1.6.0.md#vector-scan-env-replaces-compiled-mode))

### Security

- **ash 3.37.1 and ash_postgres 2.15.2 fix three tenancy advisories
  (EEF-CVE-2026-115627, -115635, -114214); Kiln was not exposed.**
  ([#2091](https://github.com/The-Verscienta/kiln_cms/pull/2091) · [long form](docs/changelog/v1.6.0.md#ash-tenancy-advisories))

- **bandit 1.14.0, jose 1.11.13 and ash 3.37.2 fix twenty advisories,
  bandit's HTTP/2, HTTP/1 and WebSocket issues among them.**
  ([#2094](https://github.com/The-Verscienta/kiln_cms/pull/2094) · [long form](docs/changelog/v1.6.0.md#bandit-jose-ash-advisories))

- **The release image upgrades its Debian packages and rebuilds them every
  release; v1.6.0-rc.1 had shipped 87 fixable findings from a cached layer.**
  ([#2097](https://github.com/The-Verscienta/kiln_cms/pull/2097) · [long form](docs/changelog/v1.6.0.md#image-debian-packages))

- **bandit 1.14.1 fixes EEF-CVE-2026-116078 (HIGH): HTTP/2 request bodies sent
  as 1-byte DATA frames amplified memory use. Kiln serves HTTP/2, so upgrade.**
  ([#2099](https://github.com/The-Verscienta/kiln_cms/issues/2099), [#2100](https://github.com/The-Verscienta/kiln_cms/issues/2100))

## [1.5.1] - 2026-10-24

Long form: [docs/changelog/v1.5.1.md](docs/changelog/v1.5.1.md) —
the 1.5.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Fixed

- **JSON:API and GraphQL serve a `:reference` field's target under its
  current slug and title, not the ones stored when the referrer was saved.**
  ([#2059](https://github.com/The-Verscienta/kiln_cms/pull/2059) · [long form](docs/changelog/v1.5.1.md#fresh-reference-labels))

- **The release image builds again under OTP 29.1.1, whose `:httpc` refused
  GitHub's ~10.7 KB release-redirect headers.**
  ([#2062](https://github.com/The-Verscienta/kiln_cms/pull/2062) · [long form](docs/changelog/v1.5.1.md#httpc-header-limit))

### Security

- **req_llm 1.29.0 (CRITICAL EEF-CVE-2026-107685: WebSocket streaming
  skipped TLS verification) and plug_crypto 2.2.1 (CVE-2026-105963).**
  ([#2057](https://github.com/The-Verscienta/kiln_cms/pull/2057) · [long form](docs/changelog/v1.5.1.md#req-llm-tls-advisory))

## [1.5.0] - 2026-10-18

Long form: [docs/changelog/v1.5.0.md](docs/changelog/v1.5.0.md) —
the 1.5.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **After deploying, run a firing sweep once (`mix kiln.refire_all`, or
  `KilnCMS.Firing.Sweep.run()` over `bin/kiln_cms rpc`), so artifacts fired
  before 1.5 stop naming draft reference targets and join the re-fire graph.**
  ([long form](docs/changelog/v1.5.0.md#refire-after-1-5))

### Added

- **Related content uses the reference picker: search, reorder, remove and
  open, over the record's own type, with the order kept.**
  ([#2030](https://github.com/The-Verscienta/kiln_cms/pull/2030) · [long form](docs/changelog/v1.5.0.md#related-content-uses-the-reference-picker))

- **The fields admin asks for a relationship as one: "A relationship", then both
  sides ("Recipe links to Ingredient"), then how many on each side; the field
  list reads it back from both sides in one sentence.**
  ([#2025](https://github.com/The-Verscienta/kiln_cms/issues/2025))

- **API clients can connect, disconnect and reorder references: GraphQL's
  `add<Type>References`, `remove<Type>References` and `move<Type>Reference`, and
  payload-link routes at `/api/json/content-links`.**
  ([#2014](https://github.com/The-Verscienta/kiln_cms/pull/2014) · [long form](docs/changelog/v1.5.0.md#api-clients-can-connect-disconnect-and-reorder-references-graphqls))

- **Reference fields gain `max_sources`, a limit per target, and
  `on_target_delete`: keep, clear or restrict on a permanent delete.**
  ([#2017](https://github.com/The-Verscienta/kiln_cms/pull/2017) · [long form](docs/changelog/v1.5.0.md#reference-target-limit-and-delete-rule))

- **`mix kiln.gen.join <type>.<field>` graduates a reference field to a typed
  Ash join resource, copies its connections, and retires the field.**
  ([#2016](https://github.com/The-Verscienta/kiln_cms/pull/2016) · [long form](docs/changelog/v1.5.0.md#graduate-a-reference-field-to-a-join-resource))

- **Connections can be added, removed and reordered from the record they point
  at, and each change is saved as an edit of the record that holds it.**
  ([#2018](https://github.com/The-Verscienta/kiln_cms/pull/2018) · [long form](docs/changelog/v1.5.0.md#connections-can-be-added-removed-and-reordered-from-the-record-they-point-at))

- **A reference field can name its other side, and every record it connects
  shows the records connecting to it: "Recipes using this ingredient".**
  ([#2015](https://github.com/The-Verscienta/kiln_cms/pull/2015) · [long form](docs/changelog/v1.5.0.md#a-reference-field-can-name-its-other-side-and-every-record-it-connects-shows))

- **Reads follow reference fields to the records on the other end: GraphQL's
  typed `references` / `referencedBy`, and `?expand=` on `/api/content`.**
  ([#2010](https://github.com/The-Verscienta/kiln_cms/pull/2010) · [long form](docs/changelog/v1.5.0.md#typed-nested-reads-through-references))

- **A reference custom field can carry link fields: typed details on each
  connection, such as the quantity of each ingredient a recipe connects.**
  ([#2011](https://github.com/The-Verscienta/kiln_cms/pull/2011) · [long form](docs/changelog/v1.5.0.md#a-reference-custom-field-can-carry-link-fields-details-on-each-connection))

- **Computed fields can use today's date: `today()`, `years_between`, and "Days
  until a date" and "Age in years" recipes, refreshed once a day.**
  ([#2009](https://github.com/The-Verscienta/kiln_cms/pull/2009) · [long form](docs/changelog/v1.5.0.md#computed-fields-can-use-todays-date-today-yearsbetween-and-days-until-a-date))

- **`custom_filter` filters through relationships: `has`, `has_all`, `has_none`
  and `count` on a reference field, and `has`/`has_all`/`has_none` on `tags`.**
  ([#2003](https://github.com/The-Verscienta/kiln_cms/pull/2003) · [long form](docs/changelog/v1.5.0.md#custom-filter-relationship-operators-has-has-all-has-none-count))

- **A reference custom field can hold a list of references (`multiple: true`),
  with optional `min_items` / `max_items`.**
  ([#2000](https://github.com/The-Verscienta/kiln_cms/pull/2000) · [long form](docs/changelog/v1.5.0.md#a-reference-custom-field-can-hold-a-list-of-references-multiple-true-with))

- **A reference custom field can link to several content types
  (`target_types`).**
  ([#2004](https://github.com/The-Verscienta/kiln_cms/pull/2004) · [long form](docs/changelog/v1.5.0.md#a-reference-custom-field-can-link-to-several-content-types-targettypes))

- **The editor fills a reference custom field from a search picker instead of a
  select of up to 500 records.**
  ([#2002](https://github.com/The-Verscienta/kiln_cms/pull/2002) · [long form](docs/changelog/v1.5.0.md#the-editor-fills-a-reference-custom-field-from-a-search-picker-instead-of-a))

- **The reference picker can create a record and connect it in one step: "Add
  new *Type*" next to the search.**
  ([#2005](https://github.com/The-Verscienta/kiln_cms/pull/2005) · [long form](docs/changelog/v1.5.0.md#the-reference-picker-can-create-a-record-and-connect-it-in-one-step-add-new))

- **Computed fields have a formula builder: pick a recipe and fill in the
  blanks, or write the formula with value and function palettes, and see the
  result live on your own content.**
  ([#2006](https://github.com/The-Verscienta/kiln_cms/pull/2006) · [long form](docs/changelog/v1.5.0.md#computed-field-builder))

- **A computed field can read another computed field: `{{ sum(subtotal,
  shipping) }}` over a computed `subtotal`.**
  ([#2008](https://github.com/The-Verscienta/kiln_cms/pull/2008) · [long form](docs/changelog/v1.5.0.md#a-computed-field-can-read-another-computed-field-sumsubtotal-shipping-over-a))

- **kilncms.dev now publishes Kiln's security policy at `/security`, and a
  security notice per published GitHub advisory at
  `/security-notices/<ghsa-id>`, with a feed.**
  ([#1873](https://github.com/The-Verscienta/kiln_cms/issues/1873) · [long form](docs/changelog/v1.5.0.md#kilncmsdev-now-publishes-kilns-security-policy-at-security-and-a-security))

- **Tags, tag groups and categories send webhooks: `tag.created`, `tag.updated`,
  `tag.deleted`, and the same for `tag_group` and `category`.**
  ([#1965](https://github.com/The-Verscienta/kiln_cms/issues/1965) · [long form](docs/changelog/v1.5.0.md#tags-tag-groups-and-categories-send-webhooks-tagcreated-tagupdated-tagdeleted))

- **A release can adopt imported images: `bin/kiln_cms rpc
  'KilnCMS.Release.adopt_image_backend()'`. System → Image backend labels it
  and the Mix task, each with a dry run first.**
  ([#1988](https://github.com/The-Verscienta/kiln_cms/pull/1988) · [long form](docs/changelog/v1.5.0.md#release-adopt-image-backend))

- **A media custom field can hold a gallery: an ordered set of images rather
  than one.**
  ([#1992](https://github.com/The-Verscienta/kiln_cms/pull/1992) · [long form](docs/changelog/v1.5.0.md#media-field-gallery))

- **Every publish and withdrawal is measured end to end: one propagation
  record per transition, `mix kiln.propagation` for p50/p95, and a telemetry
  event to graph it.**
  ([#1927](https://github.com/The-Verscienta/kiln_cms/issues/1927) · [long form](docs/changelog/v1.5.0.md#propagation-records))

### Fixed

- **`mix kiln.gen.join` keeps a reference field's target rules: a graduated
  `on_target_delete: :restrict` still refuses the purge, and `max_sources` still
  caps connections.**
  ([#2024](https://github.com/The-Verscienta/kiln_cms/issues/2024) · [long form](docs/changelog/v1.5.0.md#gen-join-keeps-target-rules))

- **Messages that name a content type no longer put "a" in front of it ("A
  Ingredient can't be deleted…", "Connect a Article…").**
  ([#2023](https://github.com/The-Verscienta/kiln_cms/issues/2023))

- **GraphQL's `referencedBy(inverse:)` lists the connecting records on entries
  of admin-defined types too; it returned an empty list there.**
  ([#2026](https://github.com/The-Verscienta/kiln_cms/pull/2026) · [long form](docs/changelog/v1.5.0.md#graphql-referenced-by-inverse-on-entries))

- **An automation rule for "any content type" no longer fires when a content
  release is published; a rule scoped to `release` still does.**
  ([#1995](https://github.com/The-Verscienta/kiln_cms/issues/1995) · [long form](docs/changelog/v1.5.0.md#automation-any-type-rules-ignore-release-published))

- **Publishing or withdrawing an entry of an archived dynamic type now opens
  a propagation record, and domain events no longer enqueue a federation job
  that only skips.**
  ([#2012](https://github.com/The-Verscienta/kiln_cms/pull/2012) · [long form](docs/changelog/v1.5.0.md#propagation-archived-types-federation-domain-events))

- **A new content type can no longer be named after a built-in webhook event
  namespace (`release`, `task`, `form`, `experiment`, `membership`).**
  ([#1994](https://github.com/The-Verscienta/kiln_cms/issues/1994) · [long form](docs/changelog/v1.5.0.md#reserved-event-namespaces))

- **A variant job no longer takes an image backend's failed or rate-limited
  read for a deleted original.**
  ([#1988](https://github.com/The-Verscienta/kiln_cms/pull/1988) · [long form](docs/changelog/v1.5.0.md#variant-worker-backend-errors))

- **Regenerating variants skips images over the pixel cap instead of
  re-reading each original on every run.**
  ([#1988](https://github.com/The-Verscienta/kiln_cms/pull/1988) · [long form](docs/changelog/v1.5.0.md#regeneration-pixel-cap))

- **GraphQL `published*` queries without `offset` return their page fields
  (`hasNextPage`, `hasPreviousPage`, `pageNumber`, `lastPage`) again: an omitted
  `offset` now means `0`.**
  ([#1883](https://github.com/The-Verscienta/kiln_cms/issues/1883))

- **Renaming a document now re-fires the documents that point at it through a
  `:reference` custom field, and their fired artifacts carry its new slug and
  title.**
  ([#1998](https://github.com/The-Verscienta/kiln_cms/pull/1998) · [long form](docs/changelog/v1.5.0.md#renaming-a-document-now-re-fires-the-documents-that-point-at-it-through-a))

### Security

- **bandit 1.13.0 fixes EEF-CVE-2026-105660 (a client could choose
  `conn.host`/`conn.port` via the HTTP/1 request target) and the HTTP/2 DoS
  EEF-CVE-2026-105659, so the endpoint speaks HTTP/2 again.**
  ([#1991](https://github.com/The-Verscienta/kiln_cms/issues/1991))

- **The `examples/phoenix_showcase` template's lock clears 23 Hex advisories
  (phoenix, phoenix_live_view, bandit, plug, mint, hpax, lazy_html), and CI
  now audits it.**
  ([#1996](https://github.com/The-Verscienta/kiln_cms/pull/1996) · [long form](docs/changelog/v1.5.0.md#phoenix-showcase-advisories))

- **A reference custom field no longer reveals a draft target to a reader who
  cannot read it: the fired artifact, JSON:API and GraphQL leave that item out
  of `custom_fields`.**
  ([#2013](https://github.com/The-Verscienta/kiln_cms/issues/2013) · [long form](docs/changelog/v1.5.0.md#reference-snapshot-hides-unreadable-targets))

## [1.4.0] - 2026-10-14

Long form: [docs/changelog/v1.4.0.md](docs/changelog/v1.4.0.md) —
the 1.4.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **A Dockerfile that runs `mix deps.get` before copying the whole core must
  also copy `config/project_deps_hook.exs`, which `mix.exs` now requires.**
  ([long form](docs/changelog/v1.4.0.md#project-deps-docker))

- **A Dockerfile that runs `mix deps.get` before copying the whole core must
  first `COPY sdk/kiln_plugin sdk/kiln_plugin`; the core's own Dockerfile does.**
  ([long form](docs/changelog/v1.4.0.md#plugin-sdk-docker))

- **A new, empty table — `document_chunk_embeddings` — arrives by migration;
  nothing writes to it until `chunk_long_documents` is turned on.**
  ([long form](docs/changelog/v1.4.0.md#chunked-embeddings-migration))

- **Changing `document_prefix` (as an e5 model swap does) now needs block
  vectors re-embedded too: `mix kiln.embed_all --blocks`, or a firing sweep
  (`mix kiln.refire_all`), as well as documents and tags.**
  ([long form](docs/changelog/v1.4.0.md#block-embedding-prefixes-upgrade))

### Added

- **A retraction webhook (`unpublished`, `archived`, `deleted`) can no longer
  be lost to endpoint auto-disable, and when one exhausts its retries an
  editor is told.** ([#1926](https://github.com/The-Verscienta/kiln_cms/issues/1926) · [long form](docs/changelog/v1.4.0.md#retraction-guarantee))

- **An overlay installs dependency plugins through a git-ignored
  `config/project_deps.exs`, locked in `config/project.lock`, so the core's
  `mix.exs` and `mix.lock` never change.**
  ([#1967](https://github.com/The-Verscienta/kiln_cms/issues/1967) · [long form](docs/changelog/v1.4.0.md#project-deps))

- **Plugins can ship as Hex, git or `path:` dependencies: the plugin contract
  moved, under the same module names, into its own package, `kiln_plugin`.**
  ([#1909](https://github.com/The-Verscienta/kiln_cms/issues/1909) · [long form](docs/changelog/v1.4.0.md#plugin-sdk))

- **Advisory checks can ship in a dependency plugin, and `mix kiln.gen.plugin
  --dep` scaffolds one.**
  ([#1909](https://github.com/The-Verscienta/kiln_cms/issues/1909) · [long form](docs/changelog/v1.4.0.md#plugin-sdk-advisories))

- **A plugin can contribute an image backend (`Kiln.ImageBackend`) — an
  external service such as Cloudflare Images that takes new image uploads and
  renders their variants and transforms from URLs.**
  ([#1955](https://github.com/The-Verscienta/kiln_cms/issues/1955) · [long form](docs/changelog/v1.4.0.md#image-backends))

- **System → Image backend shows the selected backend's state, whether its
  service answers, and how much of the site's library it holds.**
  ([#1980](https://github.com/The-Verscienta/kiln_cms/pull/1980) · [long form](docs/changelog/v1.4.0.md#image-backend-status))

- **`/api/ask` can rerank its merged candidates once instead of each content
  type's, blend the reranker's order with the fused one, and hold a source
  the question names at its fused rank; all off by default.**
  ([#1973](https://github.com/The-Verscienta/kiln_cms/issues/1973) · [long form](docs/changelog/v1.4.0.md#ask-union-rerank))

- **The reranker's compiled shape (`rerank_batch_size`,
  `rerank_sequence_length`) and how it meets the fused order (`rerank_mode`,
  `SEARCH_RERANK_MODE`) are configurable; the defaults are unchanged.**
  ([#1973](https://github.com/The-Verscienta/kiln_cms/issues/1973) · [long form](docs/changelog/v1.4.0.md#rerank-shape-and-mode))

- **Semantic search can see past the first 512 tokens of a long record:
  `chunk_long_documents` embeds the rest of its text in overlapping chunks.**
  ([#1972](https://github.com/The-Verscienta/kiln_cms/issues/1972) · [long form](docs/changelog/v1.4.0.md#chunked-embeddings))

- **Hybrid search's relevance floor can judge the any-term (OR) keyword leg's
  hits too, and the floor is a runtime setting.**
  ([#1970](https://github.com/The-Verscienta/kiln_cms/issues/1970) · [long form](docs/changelog/v1.4.0.md#search-floor-legs))

- **`mix kiln.embed_all --blocks` re-embeds the block index too, so a model,
  pooling or `document_prefix` change reaches every block vector.**
  ([#1971](https://github.com/The-Verscienta/kiln_cms/issues/1971) · [long form](docs/changelog/v1.4.0.md#embed-all-blocks))

- **Search measurement runs can scan vectors at `ef_search` 200 or exactly
  (`KILN_HNSW_EF_SEARCH`, `KILN_VECTOR_SEARCH_EXACT`, `--ef-search`, `--exact`),
  and the search eval reports name the scan mode they ran under.**
  ([#1969](https://github.com/The-Verscienta/kiln_cms/issues/1969) · [long form](docs/changelog/v1.4.0.md#vector-scan-knob))

### Changed

- **The browser suite now drives live co-editing: two peers type into one
  rich-text block and each sees the other's words and caret.**
  ([#1963](https://github.com/The-Verscienta/kiln_cms/pull/1963) · [long form](docs/changelog/v1.4.0.md#collab-e2e))

- **The reranker reads a record's title and its `search_text`, not its title
  and excerpt, so a record with no excerpt is no longer judged on its title
  alone.**
  ([#1973](https://github.com/The-Verscienta/kiln_cms/issues/1973) · [long form](docs/changelog/v1.4.0.md#rerank-search-text))

### Fixed

- **`mix kiln.plugins.doctor`'s image-backend check no longer reports a plugin's
  backend as undeclared when the plugin module isn't loaded yet.**
  ([#1955](https://github.com/The-Verscienta/kiln_cms/issues/1955))

- **Clicking a rich-text block's toolbar button keeps the caret in the text, so
  the first letters typed straight after Bold are no longer lost.**
  ([#1964](https://github.com/The-Verscienta/kiln_cms/pull/1964) · [long form](docs/changelog/v1.4.0.md#toolbar-keeps-editor-focus))

- **Block vectors and the block search query now get `document_prefix` and
  `query_prefix`, so an asymmetric model such as multilingual-e5 embeds the
  block leg to spec.**
  ([#1939](https://github.com/The-Verscienta/kiln_cms/issues/1939) · [long form](docs/changelog/v1.4.0.md#block-embedding-prefixes))

### Security

- **The app server answers HTTP/1.1 only: Bandit's HTTP/2 stack is off until a
  fix for EEF-CVE-2026-105659 (an HTTP/2 flow-control DoS) is released.**
  ([#1985](https://github.com/The-Verscienta/kiln_cms/pull/1985) · [long form](docs/changelog/v1.4.0.md#bandit-http2-off))

- **prosemirror-view 1.42.6 for GHSA-c8x8-7fp4-3x9w: pasting HTML into the
  rich-text editor can no longer run script.**
  ([#1956](https://github.com/The-Verscienta/kiln_cms/pull/1956) · [long form](docs/changelog/v1.4.0.md#prosemirror-view-paste-xss))

- **The rich-text editor moves to TipTap 3 for GHSA-cp6q-959q-f8rh, and keeps
  underlines it used to drop; a co-editing tab still on the old bundle edits
  solo until it reloads.**
  ([#1957](https://github.com/The-Verscienta/kiln_cms/pull/1957) · [long form](docs/changelog/v1.4.0.md#tiptap-3))

## [1.3.0] - 2026-10-12

Long form: [docs/changelog/v1.3.0.md](docs/changelog/v1.3.0.md) —
the 1.3.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Added

- **Content webhooks carry `data.affected`: the published documents whose
  fired artifacts embed this one, so a consumer can invalidate those pages
  too instead of waiting out a TTL.**
  ([#1925](https://github.com/The-Verscienta/kiln_cms/issues/1925) · [long form](docs/changelog/v1.3.0.md#webhook-affected))

- **`mix kiln.plugins.doctor` notes a plugin with no `summary/0` (or the
  generator's `TODO:` placeholder) without failing the run.**
  ([#1942](https://github.com/The-Verscienta/kiln_cms/issues/1942))

- **The content list filters on records never reviewed (`?reviewed=never`) and
  on records missing a consent kind (`?consent_missing=<kind>`); the governance
  dashboard links both as work queues.**
  ([#1953](https://github.com/The-Verscienta/kiln_cms/pull/1953) · [long form](docs/changelog/v1.3.0.md#review-work-queues))

### Changed

- **The path forward's wedge minors are 1.3 to 1.8: v1.2.0 shipped the
  toolchain move without them.**
  ([#1945](https://github.com/The-Verscienta/kiln_cms/pull/1945) · [long form](docs/changelog/v1.3.0.md#wedge-minors-renumbered))

- **A `<type>Changed` GraphQL subscription now tells anonymous subscribers
  when a published record is unpublished or archived, as `destroyed`.**
  ([#1925](https://github.com/The-Verscienta/kiln_cms/issues/1925) · [long form](docs/changelog/v1.3.0.md#subscription-retraction))

### Fixed

- **The reranker scores relevance instead of 1.0 for every pair, and a reranker
  model that cannot be loaded no longer stops Kiln from booting.**
  ([#1941](https://github.com/The-Verscienta/kiln_cms/pull/1941) · [long form](docs/changelog/v1.3.0.md#the-reranker-scores-relevance-instead-of-10-for-every-pair-and-a-reranker-model))

## [1.2.1] - 2026-10-11

Long form: [docs/changelog/v1.2.1.md](docs/changelog/v1.2.1.md) —
the 1.2.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Fixed

- **A composite custom field no longer blanks every part, and loses what was
  typed, when one part fails validation.**
  ([#1923](https://github.com/The-Verscienta/kiln_cms/pull/1923) · [long form](docs/changelog/v1.2.1.md#composite-field-keeps-typed-parts))

## [1.2.0] - 2026-10-10

Long form: [docs/changelog/v1.2.0.md](docs/changelog/v1.2.0.md) —
the 1.2.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **Building from source now needs Elixir 1.20.4 / OTP 29.1.1 (and Node
  22.23.3 for the assets); move your project's `.tool-versions` to match
  before `mix kiln.update`.**
  ([long form](docs/changelog/v1.2.0.md#building-from-source-needs-elixir-1-20))

### Added

- **`docs/system-requirements.md`: what a machine needs to run, build and
  develop Kiln, plus three deployment presets under `deploy/presets/`.**
  ([#1931](https://github.com/The-Verscienta/kiln_cms/issues/1931) · [long form](docs/changelog/v1.2.0.md#system-requirements))

- **`mix kiln.import.ghost` imports a Ghost JSON export: posts, pages, tags,
  images, SEO fields and bylines, members-only posts kept gated, and a
  redirect from every old URL.**
  ([#1876](https://github.com/The-Verscienta/kiln_cms/issues/1876) · [long form](docs/changelog/v1.2.0.md#mix-kiln-import-ghost))

- **The importers run from a release: `bin/kiln_cms rpc
  'KilnCMS.Release.import_wordpress(path, dry_run: true)'`, and likewise
  `import_ghost/2` and `import_content/2`.**
  ([long form](docs/changelog/v1.2.0.md#importers-from-a-release))

- **Public "Kiln vs" pages for WordPress, Ghost, Strapi, Payload and Directus,
  plus WordPress and Ghost migration guides, every competitor claim dated
  and sourced.**
  ([#1876](https://github.com/The-Verscienta/kiln_cms/issues/1876) · [long form](docs/changelog/v1.2.0.md#kiln-vs-pages-and-migration-guides))

- **A *Newsletter sign-up* block puts an email sign-up on any page; it adds
  people to the newsletter list with double opt-in.**
  ([#1870](https://github.com/The-Verscienta/kiln_cms/issues/1870) · [long form](docs/changelog/v1.2.0.md#newsletter-signup-block))

### Changed

- **The toolchain moves to Elixir 1.20.4 / OTP 29.1.1 and Node 22.23.3 in CI
  and the release image; building from source now needs Elixir 1.20+.**
  ([#1934](https://github.com/The-Verscienta/kiln_cms/issues/1934) · [long form](docs/changelog/v1.2.0.md#toolchain-elixir-1-20-otp-29))

- **`docs/path-forward.md` sets Kiln's direction from 1.1 (live delivery plus
  provable, governed publishing) and the 2.0, 3.0 and 4.0 milestones.**
  ([#1924](https://github.com/The-Verscienta/kiln_cms/issues/1924) · [long form](docs/changelog/v1.2.0.md#path-forward))

- **Custom fields sit in the editor's main column, under the blocks, instead
  of behind the inspector's Settings tab.**
  ([#1916](https://github.com/The-Verscienta/kiln_cms/pull/1916) · [long form](docs/changelog/v1.2.0.md#custom-fields-under-the-blocks))

- **The newsletter's sign-up and unsubscribe pages render in the site's own
  layout instead of as bare unstyled pages.**
  ([long form](docs/changelog/v1.2.0.md#newsletter-pages-in-site-chrome))

### Fixed

- **The plugin docs no longer promise Hex or git-dependency plugins: a plugin
  compiles only as a `projects/<name>/` directory, and is shared as a git
  repository a site vendors there.**
  ([#1909](https://github.com/The-Verscienta/kiln_cms/issues/1909))

### Security

- **decimal 3.2.0 for EEF-CVE-2026-97853: `Decimal.round/3` no longer
  allocates without bound on a caller-chosen `places`.**
  ([#1933](https://github.com/The-Verscienta/kiln_cms/issues/1933) · [long form](docs/changelog/v1.2.0.md#decimal-3-2-0-round-allocation))

- **Ash 3.34.6: an MCP read tool's `count`/`exists`/`aggregate` result no
  longer skips related resources' read policies in its filter.**
  ([long form](docs/changelog/v1.2.0.md#ash-3-34-6-aggregate-policies))

## [1.1.0] - 2026-10-06

Long form: [docs/changelog/v1.1.0.md](docs/changelog/v1.1.0.md) —
the 1.1.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **Search now needs PostgreSQL's `unaccent` extension; the upgrade migration
  installs it, refolds non-ASCII search rows and rebuilds the title indexes.**
  ([#1628](https://github.com/The-Verscienta/kiln_cms/issues/1628) · [long form](docs/changelog/v1.1.0.md#search-now-needs-postgresqls-unaccent-extension))

- **The upgrade writes a link edge for every stored `:reference` custom field
  value; after restoring a pre-1.1 backup, run `mix kiln.links.backfill`.**
  ([#1594](https://github.com/The-Verscienta/kiln_cms/issues/1594) · [long form](docs/changelog/v1.1.0.md#reference-edges-backfill))

### Added

- **`/editor/organize`: semantic clusters, bulk tag review, an under-organized
  queue, taxonomy health and search gaps — only with semantic search on.**
  ([#1596](https://github.com/The-Verscienta/kiln_cms/issues/1596) · [long form](docs/changelog/v1.1.0.md#derived-organization-at-editororganize))

- **The structure view flags published documents that no menu links to.**
  ([#1597](https://github.com/The-Verscienta/kiln_cms/issues/1597) · [long form](docs/changelog/v1.1.0.md#the-structure-view-flags-published-documents-no-menu-links-to))

- **A structure view for arranging a content tree: drag to reorder, indent to
  nest, reachable from the content list for one type at a time.**
  ([#1597](https://github.com/The-Verscienta/kiln_cms/issues/1597) · [long form](docs/changelog/v1.1.0.md#a-structure-view-for-arranging-a-content-tree))

- **A document's URL can follow the content tree: an `[ancestors]` alias token,
  and moving a section re-derives the paths beneath it without overwriting
  hand-written ones.**
  ([#1597](https://github.com/The-Verscienta/kiln_cms/issues/1597) · [long form](docs/changelog/v1.1.0.md#a-documents-url-can-follow-the-content-tree))

- **Documents can sit under one another: set a parent from the content editor,
  with cycles, cross-site parents and anything nesting past five levels
  refused.**
  ([#1597](https://github.com/The-Verscienta/kiln_cms/issues/1597) · [long form](docs/changelog/v1.1.0.md#documents-can-sit-under-one-another-the-content-tree))

- **System → Plugins says what each plugin adds — its blocks, field types, pages
  and content types by name — and flags a plugin with no summary.**
  ([#1888](https://github.com/The-Verscienta/kiln_cms/issues/1888))

- **The content list filters by author, category, tag, language, update date
  and review health, sorts by update, publish date or title, and saves a
  filter as a named view.**
  ([#1854](https://github.com/The-Verscienta/kiln_cms/issues/1854) · [long form](docs/changelog/v1.1.0.md#the-content-list-filters-and-saves-views))

- **On Fly.io, Railway and DigitalOcean, rate limits can be per visitor:
  `CLIENT_IP_HEADER` reads the platform proxy's own client-address header.**
  ([#1548](https://github.com/The-Verscienta/kiln_cms/issues/1548) · [long form](docs/changelog/v1.1.0.md#on-fly-io-railway-and-digitalocean-rate-limits-can-be-per-visitor))

- **`:reference` custom fields are also `ContentLink` edges: *Linked from* in
  the editor, broken-reference warnings, and `incoming_links` on the API.**
  ([#1594](https://github.com/The-Verscienta/kiln_cms/issues/1594) · [long form](docs/changelog/v1.1.0.md#reference-fields-are-also-link-edges))

- **Field-level localization: a field can be shared across a document's
  locale variants, or inherited along the site's fallback chain when empty.**
  ([#1327](https://github.com/The-Verscienta/kiln_cms/issues/1327) · [#1860](https://github.com/The-Verscienta/kiln_cms/issues/1860) · [long form](docs/changelog/v1.1.0.md#field-level-localization))

- **Plugin blocks get editor seams: their own label, icon and description,
  field hints, a row editor for `item_keys:` list fields, and live rendering.**
  ([#1865](https://github.com/The-Verscienta/kiln_cms/pull/1865) · [long form](docs/changelog/v1.1.0.md#plugin-blocks-get-editor-seams))

- **Each published GitHub release now becomes a page on kilncms.dev at
  `/releases/<version>`, listed at `/releases`.**
  ([#1870](https://github.com/The-Verscienta/kiln_cms/issues/1870) · [long form](docs/changelog/v1.1.0.md#each-published-github-release-now-becomes-a-page-on-kilncmsdev-at))

- **Each site can publish a `/.well-known/security.txt` (RFC 9116), set by an
  admin at Configure → Organization → Security contact.**
  ([#1873](https://github.com/The-Verscienta/kiln_cms/issues/1873) · [long form](docs/changelog/v1.1.0.md#each-site-can-publish-a-well-knownsecuritytxt-rfc-9116-set-by-an-admin-at))

### Changed

- **The content list opens on a count per stage, rows show author, type and last
  update with one next step up front, and bulk actions appear on selection.**
  ([#1904](https://github.com/The-Verscienta/kiln_cms/issues/1904))

- **Searchable custom fields are indexed as text: HTML stripped, entities
  decoded, and a project extractor can decode JSON, pick keys and set order.**
  ([#1585](https://github.com/The-Verscienta/kiln_cms/issues/1585) · [long form](docs/changelog/v1.1.0.md#searchable-custom-fields-are-indexed-as-text))

- **Re-indexing search text and storing an embedding no longer move a
  document's `updated_at`.**
  ([#1585](https://github.com/The-Verscienta/kiln_cms/issues/1585) · [long form](docs/changelog/v1.1.0.md#re-indexing-no-longer-moves-updated-at))

- **The update check asks kilncms.dev's release feed first and lists the
  release's highlights; GitHub is the fallback, and forks skip the feed.**
  ([#1877](https://github.com/The-Verscienta/kiln_cms/issues/1877) · [long form](docs/changelog/v1.1.0.md#the-update-check-asks-kilncms-devs-release-feed-first))

- **The sync API's first page stays under 15 ms p95 from 10
  concurrent clients, where it took 31–57 ms.** Same response, byte for
  byte.
  ([#1713](https://github.com/The-Verscienta/kiln_cms/issues/1713) · [long form](docs/changelog/v1.1.0.md#the-sync-apis-first-page-stays-under-15-ms-p95-from-10-concurrent))

- **Search ranks faster under load: the query is parsed once per statement,
  not once per matching row, and `/api/search` skips an empty entries section.**
  ([#1725](https://github.com/The-Verscienta/kiln_cms/issues/1725) · [long form](docs/changelog/v1.1.0.md#search-ranks-faster-under-load))

- **Every release candidate is canaried on kilncms.dev before the final, and
  the headless API guides carry examples that run against it anonymously.**
  ([#1869](https://github.com/The-Verscienta/kiln_cms/issues/1869) · [#1872](https://github.com/The-Verscienta/kiln_cms/issues/1872) · [long form](docs/changelog/v1.1.0.md#release-candidates-are-canaried-on-kilncms-dev))

### Fixed

- **The editor's tag suggestions no longer fail on an org with more unindexed
  tags than the editor's embedding window, or use up that window on refusals.**
  ([#1596](https://github.com/The-Verscienta/kiln_cms/issues/1596) · [long form](docs/changelog/v1.1.0.md#tag-suggestions-on-a-large-unindexed-taxonomy))

- **Search folds diacritics: `Zusanli` finds `Zúsānlǐ`, `creme brulee` finds
  `Crème brûlée`, in every full-text leg.**
  ([#1628](https://github.com/The-Verscienta/kiln_cms/issues/1628) · [long form](docs/changelog/v1.1.0.md#search-folds-diacritics))

- **A custom field flagged `searchable` is indexed with the record's text, so
  search finds a record by a Chinese name or a Latin binomial.**
  ([#1585](https://github.com/The-Verscienta/kiln_cms/issues/1585) · [long form](docs/changelog/v1.1.0.md#a-custom-field-flagged-searchable-is-indexed))

- **CI no longer fails at random with "type `_oban_job_state` can not be
  handled": the suite loads every database type before its first test.**
  ([#1796](https://github.com/The-Verscienta/kiln_cms/issues/1796) · [long form](docs/changelog/v1.1.0.md#ci-no-longer-fails-at-random-with-type-oban-job-state-can-not-be))

- **Concluding an experiment now refuses a winner that is not one of its own
  variants.**
  ([#1851](https://github.com/The-Verscienta/kiln_cms/issues/1851) · [long form](docs/changelog/v1.1.0.md#concluding-an-experiment-now-refuses-a-winner-that-is-not-one-of-its-own))

- **An overlay's composed suite no longer fails the session-salt and
  system-actor scope tests on a correct configuration.**
  ([#1866](https://github.com/The-Verscienta/kiln_cms/pull/1866) · [long form](docs/changelog/v1.1.0.md#an-overlays-composed-suite-no-longer-fails-the-session-salt-and-system-actor))

- **A plugin's console panels no longer need a copy of the core's surface test
  in an overlay's composed suite.**
  ([#1864](https://github.com/The-Verscienta/kiln_cms/issues/1864) · [long form](docs/changelog/v1.1.0.md#a-plugins-console-panels-no-longer-need-a-copy-of-the-cores-surface-test))

### Security

- **`ash` 3.34.4 closes an atom-table exhaustion advisory (EEF-CVE-2026-94201,
  HIGH); no untrusted filter path onto the affected attribute was found in
  Kiln.**
  ([long form](docs/changelog/v1.1.0.md#ash-3344-closes-an-atom-table-exhaustion-advisory))

- **A content link is readable only by someone who may read both of its ends;
  `incoming_links` no longer names the drafts that link to a published page.**
  ([#1594](https://github.com/The-Verscienta/kiln_cms/issues/1594) · [long form](docs/changelog/v1.1.0.md#content-links-readable-only-when-both-ends-are))

## [1.0.0] - 2026-10-02

Long form: [docs/changelog/v1.0.0.md](docs/changelog/v1.0.0.md) —
the 1.0.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **1.0 is a major version: move to it with `mix kiln.update --allow-major`,
  from 0.12.1, after 0.12's own upgrade steps.**
  ([#1545](https://github.com/The-Verscienta/kiln_cms/issues/1545) · [long form](docs/changelog/v1.0.0.md#upgrade-to-1-0-with-allow-major-from-0-12))

- **Set this deployment's own session salts if you still use the shipped
  defaults; changing them signs everyone out once.**
  ([#1536](https://github.com/The-Verscienta/kiln_cms/issues/1536) · [long form](docs/changelog/v1.0.0.md#set-deployment-specific-session-salts))

- **Upgrading revokes nothing by itself: if an account changed or reset its
  password on an earlier release because it may have leaked, do it again (or
  use *Sign out everywhere*).**
  ([#734](https://github.com/The-Verscienta/kiln_cms/issues/734) · [long form](docs/changelog/v1.0.0.md#password-rotation-upgrade-revokes-nothing-retroactively))

- **A new index on every content table's titles is built `CONCURRENTLY` by the
  migration; if it is interrupted, drop the invalid index and migrate again.**
  ([#1712](https://github.com/The-Verscienta/kiln_cms/issues/1712) · [long form](docs/changelog/v1.0.0.md#a-new-index-on-every-content-tables-titles-is-built-concurrently-by-the))

- **Jobs already stuck `executing` from earlier deploys run again (or are
  discarded) within a minute of upgrading.**
  ([#1718](https://github.com/The-Verscienta/kiln_cms/issues/1718) · [long form](docs/changelog/v1.0.0.md#jobs-already-stuck-executing-from-earlier-deploys-run-again-or-are-discarded))

- **Run `mix kiln.org_slugs` to find organizations whose slug can't be a hostname.**
  ([#1710](https://github.com/The-Verscienta/kiln_cms/issues/1710) · [long form](docs/changelog/v1.0.0.md#run-mix-kilnorgslugs-to-find-organizations-whose-slug-cant-be-a-hostname))

- **On a multi-org deployment with `KILN_CONSOLE_HOST` set, add
  `*.<console host>` to DNS and TLS before upgrading.**
  ([#1688](https://github.com/The-Verscienta/kiln_cms/issues/1688) · [long form](docs/changelog/v1.0.0.md#on-a-multi-org-deployment-with-kiln_console_host-set-add-console-host-to-dns))

- **Before upgrading to 1.0, run `mix kiln.blocks.backfill` on 0.12, and move any
  code that writes legacy `type`/`content`/`data` blocks to the typed shape.**
  ([#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543) · [long form](docs/changelog/v1.0.0.md#before-upgrading-to-10-run-the-block-backfill))

- **On 0.12, before `mix kiln.update --allow-major` to 1.0: run the block
  backfill and `mix kiln.deprecations --migrate-audiences`, and drain the queue.**
  ([#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543) · [long form](docs/changelog/v1.0.0.md#on-012-before-upgrading-to-10))

- **Review webhook endpoints marked *Receives unpublished content* under
  `/editor/webhooks`; untick the draft events on any that shouldn't get drafts.**
  ([#1776](https://github.com/The-Verscienta/kiln_cms/issues/1776) · [long form](docs/changelog/v1.0.0.md#review-webhook-endpoints-that-receive-unpublished-content))

- **Public links now use `https://<PHX_HOST>`; set `PUBLIC_BASE_URL` if your
  public site is served from a different origin.**
  ([#1833](https://github.com/The-Verscienta/kiln_cms/issues/1833) · [long form](docs/changelog/v1.0.0.md#public-links-now-use-phx-host))

- **Tell authors that Save draft on a published entry now holds every content
  field until *Publish changes*; a webhook receiver hears `<type>.updated`
  when the changes are published, not when they are saved.**
  ([#1815](https://github.com/The-Verscienta/kiln_cms/issues/1815) · [long form](docs/changelog/v1.0.0.md#save-draft-holds-content-fields-until-publish-changes))

- **Treat sign-in links shown in mail delivery errors from an earlier release
  as exposed.** The upgrade scrubs them from stored jobs, but not from logs or
  Sentry.
  ([#1843](https://github.com/The-Verscienta/kiln_cms/issues/1843) · [long form](docs/changelog/v1.0.0.md#treat-sign-in-links-in-old-mail-errors-as-exposed))

### Breaking

- **On a multi-org install with `KILN_CONSOLE_HOST` set, each non-default
  org's console moves to `<slug>.<console host>`: add wildcard DNS and a
  wildcard TLS certificate for `*.<console host>` before upgrading.**
  ([#1688](https://github.com/The-Verscienta/kiln_cms/issues/1688) · [long form](docs/changelog/v1.0.0.md#on-a-multi-org-install-with-kiln_console_host-set-each-non-default-orgs-console))

- **Remove `TypedBlocks.to_legacy/1`, `TypedBlocks.from_legacy/1` and
  `KilnCMS.CMS.Block`; use `to_typed/1` and render from typed blocks.**
  ([#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543) · [long form](docs/changelog/v1.0.0.md#remove-the-legacy-block-bridge-functions))

- **Refuse a block written in the legacy `type`/`content`/`data` shape; stored
  rows in that shape are still read.**
  ([#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543) · [long form](docs/changelog/v1.0.0.md#refuse-the-legacy-block-write-shape))

- **Remove the `published?:` option on `use KilnCMS.CMS.Content`; passing it now
  warns as an unknown option.**
  ([#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543) · [long form](docs/changelog/v1.0.0.md#remove-the-published-option))

- **Remove the `/editor/pages/:id` and `/editor/posts/:id` editor routes; each
  now answers with a `301` to `/editor/content/page|post/:id`.**
  ([#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543) · [long form](docs/changelog/v1.0.0.md#remove-the-editor-route-aliases))

- **Remove the `User.audiences` fallback for accounts with no membership; a job
  on every boot moves such accounts onto a default-organization membership.**
  ([#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543) · [long form](docs/changelog/v1.0.0.md#remove-the-user-audiences-fallback))

- **Stop running webhook and newsletter jobs queued in a pre-0.12 argument
  shape; each is cancelled with an error in the log.**
  ([#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543) · [long form](docs/changelog/v1.0.0.md#stop-running-pre-012-job-shapes))

### Added

- **A keyboard shortcut list opens from the account menu or with "?", and
  the calendar's colour key has a "?" that explains every lane and health
  pill.**
  ([#1839](https://github.com/The-Verscienta/kiln_cms/issues/1839) · [long form](docs/changelog/v1.0.0.md#keyboard-shortcuts-and-calendar-key))

- **The calendar's Lane and Health filters and the Tasks page's Anchored to
  filter each have a "?" button that explains them in a sentence or two.**
  ([#1822](https://github.com/The-Verscienta/kiln_cms/issues/1822) · [long form](docs/changelog/v1.0.0.md#console-help-tips))

- **Reorder a content type's custom fields by dragging them, or with the
  arrow buttons, on `/editor/fields`; the editor shows them in that order.**
  ([#1818](https://github.com/The-Verscienta/kiln_cms/issues/1818) · [long form](docs/changelog/v1.0.0.md#reorder-custom-fields-by-dragging-them))

- **The logo, favicon, social image and app icon on the Branding page can be
  chosen from the media library or uploaded there, with a thumbnail.**
  ([#1811](https://github.com/The-Verscienta/kiln_cms/issues/1811) · [long form](docs/changelog/v1.0.0.md#branding-images-from-the-media-library))

- **Every password box on the sign-in, register, reset-password, setup and
  change-password forms has an eye button that shows what you typed.**
  ([#1806](https://github.com/The-Verscienta/kiln_cms/issues/1806) · [long form](docs/changelog/v1.0.0.md#password-reveal-toggle))

- **The content editor has a Blocks | Markdown switch: edit the body as
  Markdown, and it comes back as blocks.**
  ([#1734](https://github.com/The-Verscienta/kiln_cms/issues/1734) · [long form](docs/changelog/v1.0.0.md#editor-markdown-view))

- **`mix kiln.migrations.check` fails a PR whose new migration breaks the
  release still serving mid-deploy.**
  ([#1716](https://github.com/The-Verscienta/kiln_cms/issues/1716) · [long form](docs/changelog/v1.0.0.md#mix-kilnmigrationscheck-gates-expand-contract))

- **Rich-text blocks turn lists into real lists: typed with "•" or "1)", pasted
  as bullet characters (a PDF, an email), or pasted from Word with nesting
  kept.**
  ([#1729](https://github.com/The-Verscienta/kiln_cms/issues/1729))

- **Editing in place can add a paragraph, heading or quote between blocks or at
  the end of the page.**
  ([#1801](https://github.com/The-Verscienta/kiln_cms/issues/1801) · [long form](docs/changelog/v1.0.0.md#editing-in-place-can-add-blocks))

- **Add a new tag or category without leaving the content editor.**
  ([#1805](https://github.com/The-Verscienta/kiln_cms/issues/1805) · [long form](docs/changelog/v1.0.0.md#add-tags-and-categories-from-the-editor))

- **Settings lists where you are signed in, and signs out one session or every
  other one.**
  ([#1823](https://github.com/The-Verscienta/kiln_cms/issues/1823) · [long form](docs/changelog/v1.0.0.md#settings-lists-your-active-sessions))

- **Start new content from a day on the calendar: press its "+", choose a type,
  and the editor opens with that day as the publish date (a proposed date, for
  editors who may not publish, that an admin confirms).**
  ([#1812](https://github.com/The-Verscienta/kiln_cms/issues/1812) · [long form](docs/changelog/v1.0.0.md#new-content-on-a-calendar-day))

### Changed

- **The console points the way when something is empty or unset: Tasks,
  the overview's Structure card, the account menu's API links and the
  governance witness panel each say what to do next.**
  ([#1840](https://github.com/The-Verscienta/kiln_cms/issues/1840), [#1841](https://github.com/The-Verscienta/kiln_cms/issues/1841), [#1842](https://github.com/The-Verscienta/kiln_cms/issues/1842), [#1845](https://github.com/The-Verscienta/kiln_cms/issues/1845) · [long form](docs/changelog/v1.0.0.md#console-next-steps))

- **Creating a content type goes straight on to its fields, with the new type
  ticked; the fields form shows Options and Default value only for the field
  types that use them.**
  ([#1817](https://github.com/The-Verscienta/kiln_cms/issues/1817), [#1819](https://github.com/The-Verscienta/kiln_cms/issues/1819), [#1820](https://github.com/The-Verscienta/kiln_cms/issues/1820) · [long form](docs/changelog/v1.0.0.md#a-new-content-type-goes-straight-on-to-its-fields))

- **Keep `RichText.legacy_html` as a fallback instead of removing it;
  the nested column editor now stores Portable Text.**
  ([#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543) · [long form](docs/changelog/v1.0.0.md#keep-legacy-html-as-a-fallback))

- **Automation rules are set up with ordinary fields instead of a JSON box.**
  ([long form](docs/changelog/v1.0.0.md#automation-rules-are-set-up-with-ordinary-fields-instead-of-a-json-box))

- **The automation builder reads as steps and says each rule back as a
  sentence.**
  ([long form](docs/changelog/v1.0.0.md#the-automation-builder-reads-as-steps-and-says-each-rule-back-as-a-sentence))

- **The automation builder offers ready-made recipes and a preview on real
  content.**
  ([long form](docs/changelog/v1.0.0.md#the-automation-builder-offers-ready-made-recipes-and-a-preview-on-real-content))

- **Console lists share one empty state; long settings pages get a table of
  contents; screen crumbs point at their real parent.**
  ([#1678](https://github.com/The-Verscienta/kiln_cms/issues/1678) · [#1680](https://github.com/The-Verscienta/kiln_cms/issues/1680) · [long form](docs/changelog/v1.0.0.md#console-lists-share-one-empty-state-long-settings-pages-get-a-table-of-contents))

- **The release image's `latest` tag moves only to the highest final release,
  and from 1.0.0 a floating major tag (`1`) follows the highest final release of
  its major.**
  ([#1544](https://github.com/The-Verscienta/kiln_cms/issues/1544) · [long form](docs/changelog/v1.0.0.md#the-release-images-latest-tag-moves-only-to-the-highest-final-release-and-from))

- **The content editor's chrome is on the component kit: the inspector is a
  keyboard-driven tab strip, and block controls show on focus and on touch.**
  ([#1679](https://github.com/The-Verscienta/kiln_cms/issues/1679) · [long form](docs/changelog/v1.0.0.md#the-content-editors-chrome-is-on-the-component-kit))

- **`mix kiln.authz.check` accepts only an `# authorize?: false — <reason>`
  marker directly above a bypass; prose that mentions "bypass" no longer
  counts.**
  ([#1739](https://github.com/The-Verscienta/kiln_cms/issues/1739) · [long form](docs/changelog/v1.0.0.md#authz-check-requires-a-marker))

- **The ⌘K search palette leads with a *Best match* row when a title is
  exactly what was typed.**
  ([#1781](https://github.com/The-Verscienta/kiln_cms/issues/1781) · [long form](docs/changelog/v1.0.0.md#the-search-palette-leads-with-an-exact-title-match))

- **In development, a stale or missing asset build is reported at boot and on
  the console, with the command that rebuilds it.**
  ([#1761](https://github.com/The-Verscienta/kiln_cms/issues/1761) · [long form](docs/changelog/v1.0.0.md#a-stale-local-asset-build-is-reported-in-development))

- **A Coolify build records the commit it deployed: turn on *Include Source
  Commit in Build* and the Dockerfile uses Coolify's `SOURCE_COMMIT`.**
  ([#1799](https://github.com/The-Verscienta/kiln_cms/issues/1799) · [long form](docs/changelog/v1.0.0.md#coolify-build-records-its-commit))

### Fixed

- **The overview's Forms and Webhooks cards say what each feature is, and
  show a count, a first step, or that an admin runs it, instead of a blank
  "—".**
  ([#1825](https://github.com/The-Verscienta/kiln_cms/issues/1825) · [long form](docs/changelog/v1.0.0.md#overview-cards-explain-themselves))

- **"View site" opens the public site in a new tab and says so, including
  on a deployment with its own console host.**
  ([#1827](https://github.com/The-Verscienta/kiln_cms/issues/1827) · [long form](docs/changelog/v1.0.0.md#view-site-opens-the-site))

- **Settings says what the display name is for and confirms a save beside the
  button; Passkeys says whether any are set up and shows the browser prompt.**
  ([#1828](https://github.com/The-Verscienta/kiln_cms/issues/1828), [#1829](https://github.com/The-Verscienta/kiln_cms/issues/1829) · [long form](docs/changelog/v1.0.0.md#settings-profile-and-passkey-feedback))

- **A content type's URL segment keeps following its machine name until you
  edit the segment yourself.**
  ([#1816](https://github.com/The-Verscienta/kiln_cms/issues/1816) · [long form](docs/changelog/v1.0.0.md#the-url-segment-follows-the-machine-name))

- **Production sitemaps, feeds, canonical links, preview links and newsletter
  confirmation emails link to `https://<PHX_HOST>`, not `http://localhost:4000`.**
  ([#1833](https://github.com/The-Verscienta/kiln_cms/issues/1833) · [long form](docs/changelog/v1.0.0.md#production-public-links-use-phx-host))

- **"We can't find the internet" and "Something went wrong!" no longer flash on
  a first page load; they wait until a connection problem has lasted a few
  seconds, and offer *Try again*.**
  ([#1821](https://github.com/The-Verscienta/kiln_cms/issues/1821) · [long form](docs/changelog/v1.0.0.md#connection-notices-wait-out-a-slow-first-connection))

- **Save draft on a published entry no longer puts any field live; *Publish
  changes* or a release publishes every saved change at once.**
  ([#1815](https://github.com/The-Verscienta/kiln_cms/issues/1815) · [long form](docs/changelog/v1.0.0.md#save-draft-on-a-published-entry-holds-every-content-field))

- **A new brand colour shows as soon as Branding is saved, with a button and
  link preview in light and dark mode and help text that says where it is used.**
  ([#1810](https://github.com/The-Verscienta/kiln_cms/issues/1810) · [long form](docs/changelog/v1.0.0.md#brand-colour-shows-on-save))

- **Markdown switched back to Blocks, or imported from a `.md` file, becomes
  heading, divider and one text block per section, not one long text block.**
  ([#1800](https://github.com/The-Verscienta/kiln_cms/issues/1800) · [long form](docs/changelog/v1.0.0.md#markdown-becomes-heading-divider-and-text-blocks))

- **The media library says how many files one upload takes, shows that
  uploaded files are still being processed, and ties its URL field to its
  label.**
  ([#1802](https://github.com/The-Verscienta/kiln_cms/issues/1802), [#1803](https://github.com/The-Verscienta/kiln_cms/issues/1803), [#1804](https://github.com/The-Verscienta/kiln_cms/issues/1804) · [long form](docs/changelog/v1.0.0.md#media-uploads-state-their-limit-and-show-processing))

- **Accessibility: repeated row actions in the console name the record they act
  on, the Translations table names each control's content and locale, and the
  calendar filters are announced by their label alone.**
  ([#1774](https://github.com/The-Verscienta/kiln_cms/issues/1774) · [long form](docs/changelog/v1.0.0.md#repeated-row-actions-name-the-record-they-act-on))

- **On a multi-locale site, `/fr/blog` lists the posts `/fr/blog/<slug>`
  serves, and every article keeps its language switcher.**
  ([#1765](https://github.com/The-Verscienta/kiln_cms/issues/1765) · [long form](docs/changelog/v1.0.0.md#the-blog-index-follows-the-locale-fallback-chain))

- **The seeded demo page and post, and the beta-round sandbox posts, no longer
  print their title twice.**
  ([#1767](https://github.com/The-Verscienta/kiln_cms/issues/1767) · [long form](docs/changelog/v1.0.0.md#seeded-content-no-longer-prints-its-title-twice))

- **Submitting the same piece for review twice no longer leaves the reviewer
  two identical inbox rows.**
  ([#1785](https://github.com/The-Verscienta/kiln_cms/issues/1785) · [long form](docs/changelog/v1.0.0.md#a-repeated-review-request-is-one-inbox-row-while-unread))

- **A newsletter with no confirmed subscriber to send to is refused, and the
  Send button says so.**
  ([#1775](https://github.com/The-Verscienta/kiln_cms/issues/1775) · [long form](docs/changelog/v1.0.0.md#a-newsletter-with-no-confirmed-subscriber-is-refused))

- **A custom field whose content type no longer exists no longer crashes the
  Fields screen; it is listed as orphaned, with a delete.**
  ([#1770](https://github.com/The-Verscienta/kiln_cms/issues/1770) · [long form](docs/changelog/v1.0.0.md#a-custom-field-whose-content-type-no-longer-exists-no-longer-crashes-the-fields))

- **A new API key acts as the signed-in admin unless another owner is picked;
  it no longer defaults to whichever account is listed first.**
  ([#1771](https://github.com/The-Verscienta/kiln_cms/issues/1771) · [long form](docs/changelog/v1.0.0.md#a-new-api-key-acts-as-the-signed-in-admin-by-default))

- **The Forms list shows each form's addresses that actually answer — the
  hosted page, a copyable embed snippet and the JSON API — instead of a
  `/forms/:slug` that 404s.**
  ([#1783](https://github.com/The-Verscienta/kiln_cms/issues/1783) · [long form](docs/changelog/v1.0.0.md#the-forms-list-shows-addresses-that-answer))

- **A site integration with no saved settings (storage, mail, SSO, search, AI)
  shows its enable toggle off, matching its status.**
  ([#1780](https://github.com/The-Verscienta/kiln_cms/issues/1780) · [long form](docs/changelog/v1.0.0.md#unconfigured-integrations-show-their-enable-toggle-off))

- **Sending a test email from Mail says "Test email sent to …" or why it failed,
  instead of printing the delivery adapter's raw result.**
  ([#1779](https://github.com/The-Verscienta/kiln_cms/issues/1779) · [long form](docs/changelog/v1.0.0.md#the-mail-test-send-reports-in-a-sentence))

- **Admin console wording: Home's backup notice says schedules are set by the
  operator, Content types has a browser title, Funnels' back link goes to
  Capture, and form row buttons name their form.**
  ([#1772](https://github.com/The-Verscienta/kiln_cms/issues/1772) · [long form](docs/changelog/v1.0.0.md#admin-console-wording-fixes-from-beta-round-2))

- **`mix kiln.gen.content --from` works under strict tenancy, and takes
  `--org SLUG`.**
  ([#1743](https://github.com/The-Verscienta/kiln_cms/issues/1743) · [long form](docs/changelog/v1.0.0.md#mix-kiln-gen-content-from-works-under-strict-tenancy))

- **Per-type semantic search ranks a record the query names first, however long
  the record.**
  ([#1746](https://github.com/The-Verscienta/kiln_cms/pull/1746) · [long form](docs/changelog/v1.0.0.md#per-type-semantic-search-ranks-a-record-the-query-names-first))

- **An empty heading line in a rich-text block is now visible in the editor —
  dashed, labelled with its level — so the "heading has no text" finding has
  something on screen to point at.**
  ([#1728](https://github.com/The-Verscienta/kiln_cms/issues/1728))

- **An SEO or accessibility finding below a fragment names, and jumps to, the
  right block.**
  ([#1731](https://github.com/The-Verscienta/kiln_cms/pull/1731) · [long form](docs/changelog/v1.0.0.md#a-seo-or-accessibility-finding-below-a-fragment-names-and-jumps-to-the-right))

- **Search holds at most two pooled connections, and answers `503` rather than
  `500` when the pool is full.**
  ([#1712](https://github.com/The-Verscienta/kiln_cms/issues/1712) · [long form](docs/changelog/v1.0.0.md#search-holds-at-most-two-pooled-connections-and-answers-503-rather-than-500))

- **A job killed by a deploy's shutdown is rescued after three hours instead of
  staying `executing` for ever.**
  ([#1718](https://github.com/The-Verscienta/kiln_cms/issues/1718) · [long form](docs/changelog/v1.0.0.md#a-job-killed-by-a-deploys-shutdown-is-rescued-after-three-hours-instead-of))

- **An organization's slug must be a hostname label, and is stored lowercase.**
  ([#1710](https://github.com/The-Verscienta/kiln_cms/issues/1710) · [long form](docs/changelog/v1.0.0.md#an-organizations-slug-must-be-a-hostname-label-and-is-stored-lowercase))

- **A stored block of a type the build no longer has, or one that is not a
  block, no longer fails its page's delivery.**
  ([#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543) · [long form](docs/changelog/v1.0.0.md#unreadable-stored-blocks-no-longer-fail-delivery))

- **Edited images get new variants under strict tenancy, and a media job with no
  `org_id` is cancelled with a logged error instead of doing nothing silently.**
  ([#1658](https://github.com/The-Verscienta/kiln_cms/issues/1658) · [long form](docs/changelog/v1.0.0.md#a-media-job-with-no-org-id-is-cancelled-not-silently-skipped))

- **An old newsletter confirmation link no longer re-subscribes a reader who
  unsubscribed.**
  ([#1690](https://github.com/The-Verscienta/kiln_cms/issues/1690) · [long form](docs/changelog/v1.0.0.md#an-old-newsletter-confirmation-link-no-longer-re-subscribes))

- **Picking an image from the media library keeps the alt text written on it.**
  ([#1782](https://github.com/The-Verscienta/kiln_cms/issues/1782) · [long form](docs/changelog/v1.0.0.md#picking-a-library-image-keeps-its-alt-text))

- **The Form and Fragment blocks say what they are in the block picker.**
  ([#1760](https://github.com/The-Verscienta/kiln_cms/issues/1760) · [long form](docs/changelog/v1.0.0.md#form-and-fragment-blocks-say-what-they-are-in-the-block-picker))

- **A search highlight names the title once, not two or three times before
  the body.**
  ([#1758](https://github.com/The-Verscienta/kiln_cms/issues/1758) · [long form](docs/changelog/v1.0.0.md#a-search-highlight-names-the-title-once))

- **A page in the public search results shows why it matched.**
  ([#1766](https://github.com/The-Verscienta/kiln_cms/issues/1766) · [long form](docs/changelog/v1.0.0.md#a-page-in-public-search-results-shows-why-it-matched))

- **The reconnect toasts come down with the error they report; "We can't find
  the internet" no longer stays up beside "Something went wrong!".**
  ([#1784](https://github.com/The-Verscienta/kiln_cms/issues/1784) · [long form](docs/changelog/v1.0.0.md#the-reconnect-toasts-come-down-with-the-error-they-report))

- **The console keeps its two columns when the stylesheet lacks the sidebar
  width token.**
  ([#1755](https://github.com/The-Verscienta/kiln_cms/issues/1755) · [long form](docs/changelog/v1.0.0.md#the-console-keeps-its-two-columns-without-the-sidebar-width-token))

- **The database connection no longer logs `:ssl_opts is deprecated` on every
  boot and every `bin/kiln_cms eval`.**
  ([long form](docs/changelog/v1.0.0.md#the-database-connection-no-longer-logs-ssl-opts-deprecated))

### Security

- **Changing or resetting a password now signs out every other session and
  remember-me cookie.** Before, both kept working for up to 30 days.
  ([#734](https://github.com/The-Verscienta/kiln_cms/issues/734) · [#1637](https://github.com/The-Verscienta/kiln_cms/issues/1637) · [long form](docs/changelog/v1.0.0.md#password-rotation-revokes-every-session))

- **The editor's link advisory no longer reveals content the editor cannot read.**
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#the-editors-link-advisory-no-longer-reveals-content-the-editor-cannot-read))

- **`KILN_CONSOLE_HOST` now isolates every organization's console, each on its
  own `<slug>.<console host>` origin.**
  ([#1688](https://github.com/The-Verscienta/kiln_cms/issues/1688) · [long form](docs/changelog/v1.0.0.md#kiln_console_host-now-isolates-every-organizations-console-each-on-its-own))

- **The newsletter sign-up honeypot and public forms trip on the same rule.**
  ([#1657](https://github.com/The-Verscienta/kiln_cms/issues/1657) · [long form](docs/changelog/v1.0.0.md#newsletter-sign-up-honeypot-matches-forms))

- **The accounts domain's system reads run under the policies.** The tenant
  list behind every all-orgs sweep can no longer be refused into a silent no-op.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#accounts-system-reads-run-under-the-policies))

- **Federation runs under the policies.** 24 more internal writes and reads run
  as scoped system actors; the replay check and follower ceiling fail closed.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#federation-runs-under-the-policies))

- **Notifications and Web Push run under the policies.** The task digest, a
  comment thread's recipients and push delivery run as scoped system actors;
  their lookups fail closed and a lost grant is logged, never a silent drop.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#notifications-and-web-push-run-under-the-policies))

- **Funnel lookups and the operator mix tasks run under the policies.** Funnel
  reads fail closed; the remaining mix-task bypasses each say why.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#funnel-lookups-and-the-operator-mix-tasks-run-under-the-policies))

- **The event log and the per-site settings run under the policies.** 17 more
  internal reads and writes run as system actors; those that decide fail closed.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#event-log-and-settings-run-under-the-policies))

- **Content releases, slugs, menus and the field registry run under the
  policies.** 37 CMS helper sites move to scoped system actors or the caller;
  a release's item read fails closed.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#cms-helpers-run-under-the-policies))

- **The CMS's own bookkeeping runs under the policies.** 26 sites in the
  content, comment, release and form changes move under the policies or say
  why not; the reads a write depends on fail closed.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#the-cmss-own-bookkeeping-runs-under-the-policies))

- **CMS validations look things up under the policies.** Eight reference
  checks read as the caller or a scoped system actor; a refused read rejects.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#cms-validations-look-things-up-under-the-policies))

- **The media pipeline and public forms run under the policies.** 18 more
  internal sites run as scoped system actors; the worker re-reads and field
  reads fail closed, and the quarantine reaper works under strict tenancy.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#the-media-pipeline-and-public-forms-run-under-the-policies))

- **The billing webhook pipeline runs under the policies.** A refused read no
  longer drops a payment event or recomputes a paying member to no access.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#billing-webhook-pipeline-runs-under-the-policies))

- **Webhooks, social posting and mail run under the policies.** Each uses a
  scoped system actor; the endpoint scan, the ledger re-read, the mail
  settings and the suppression lookups fail closed.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#webhooks-social-posting-and-mail-run-under-the-policies))

- **Content experiments run under the policies.** Delivery, the start guards
  and `mix kiln.experiment` use a scoped system actor, and
  every read behind an assignment or a result fails closed.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#content-experiments-run-under-the-policies))

- **The governance audit chain runs under the policies.** Anchors, checkpoints
  and the entitlement trail are read and written as a scoped system actor, and
  every one of those reads fails closed.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#the-governance-audit-chain-runs-under-the-policies))

- **The link checker runs under the policies.** 16 more internal sites run as
  a scoped system actor or carry a written reason; the counter reads fail closed.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#the-link-checker-runs-under-the-policies))

- **The newsletter send pipeline runs under the policies, which empties the
  authz backlog.** A refused subscriber or campaign read now retries instead
  of mailing nobody and marking the campaign sent.
  ([#1659](https://github.com/The-Verscienta/kiln_cms/issues/1659) · [long form](docs/changelog/v1.0.0.md#the-newsletter-send-pipeline-runs-under-the-policies-which-empties-the-authz-backlog))

- **Each system-actor grant now names the subsystems it admits.** One worker's
  grant is no longer every worker's; no behaviour changes for users.
  ([#1747](https://github.com/The-Verscienta/kiln_cms/issues/1747) · [long form](docs/changelog/v1.0.0.md#each-system-actor-grant-now-names-the-subsystems-it-admits))

- **A webhook added in the console no longer receives unpublished drafts
  unless an admin selects those events.** The form ticked every event.
  ([#1776](https://github.com/The-Verscienta/kiln_cms/issues/1776) · [long form](docs/changelog/v1.0.0.md#a-webhook-added-in-the-console-no-longer-receives-unpublished-drafts))

- **Sign-in links no longer leak into stored mail job errors, logs or
  Sentry.** A crashing mailer recorded the whole email, link included.
  ([#1843](https://github.com/The-Verscienta/kiln_cms/issues/1843) · [long form](docs/changelog/v1.0.0.md#sign-in-links-no-longer-leak-into-mail-job-errors))

## [0.12.1] - 2026-09-30

Long form: [docs/changelog/v0.12.1.md](docs/changelog/v0.12.1.md) —
the 0.12.1 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Fixed

- **An overlay that registers its own domain through its plugin no longer fails
  the core's "configured domains" test in its composed suite.**
  ([#1786](https://github.com/The-Verscienta/kiln_cms/pull/1786) · [long form](docs/changelog/v0.12.1.md#an-overlays-composed-suite-no-longer-fails-the-configured-domains-test))

### Security

- **`mint` 1.11.0 closes three advisories: HTTP/1 response smuggling and two
  HTTP/2 client memory exhaustions (EEF-CVE-2026-91043 HIGH, -92103, -94194).**
  ([#1722](https://github.com/The-Verscienta/kiln_cms/pull/1722) · [long form](docs/changelog/v0.12.1.md#mint-1110-closes-three-advisories-http1-response-smuggling-and-two-http2))

## [0.12.0] - 2026-09-27

Long form: [docs/changelog/v0.12.0.md](docs/changelog/v0.12.0.md) —
the 0.12.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **Before upgrading to 1.0, let queued webhook and newsletter jobs from before
  0.12 drain, and move accounts off the legacy audiences fallback;
  `mix kiln.deprecations` says what is left.**
  ([#1538](https://github.com/The-Verscienta/kiln_cms/issues/1538) · [long form](docs/changelog/v0.12.0.md#before-upgrading-to-10-let-queued-webhook-and-newsletter-jobs-from-before-012))

- **Run `mix kiln.blocks.backfill` once after deploying. It is safe on the live
  site, and it rewrites stored blocks — rolling the pin back does not undo
  it.**
  ([#1537](https://github.com/The-Verscienta/kiln_cms/issues/1537) · [long form](docs/changelog/v0.12.0.md#run-mix-kilnblocksbackfill-once-after-deploying))

- **If your overlay compiles with `--warnings-as-errors`, check its blocks'
  `migrate` chains first.**
  ([#1642](https://github.com/The-Verscienta/kiln_cms/issues/1642) · [long form](docs/changelog/v0.12.0.md#if-your-overlay-compiles-with-warnings-as-errors-check-its-block-migrate-chains-first))

- **A new `throttle_counters` table holds the auth budgets; run migrations as usual.**
  ([#1619](https://github.com/The-Verscienta/kiln_cms/issues/1619) · [long form](docs/changelog/v0.12.0.md#a-new-throttlecounters-table-holds-the-auth-budgets-run-migrations-as))

- **A site whose code-injection snippet opens a websocket to its vendor must
  now list that `wss://` origin under Connections.**
  ([long form](docs/changelog/v0.12.0.md#a-site-whose-code-injection-snippet-opens-a-websocket-to-its-vendor-must))

- **Before upgrading, make every webhook receiver verify
  `x-kilncms-webhook-signature`.**
  ([#1616](https://github.com/The-Verscienta/kiln_cms/issues/1616) · [long form](docs/changelog/v0.12.0.md#before-upgrading-make-every-webhook-receiver-verify-x-kilncms-webhook-signature))

- **If your `config/project.exs` restates `:ash_domains`, add
  `KilnCMS.Notifications`.**
  ([#1540](https://github.com/The-Verscienta/kiln_cms/issues/1540) · [long form](docs/changelog/v0.12.0.md#if-your-configprojectexs-restates-ash_domains-add-kilncmsnotifications))

- **On 0.8.0 or older, `mix kiln.update` shows you none of these notes.
  Read them here before moving the pin.**
  ([#1540](https://github.com/The-Verscienta/kiln_cms/issues/1540) · [long form](docs/changelog/v0.12.0.md#on-080-or-older-mix-kilnupdate-shows-you-none-of-these-notes))

- **If you set `TENANT_STRICT_HOST=false` on a multi-org deployment, give every
  host that must keep working an organization first.**
  ([#1662](https://github.com/The-Verscienta/kiln_cms/issues/1662) · [long form](docs/changelog/v0.12.0.md#tenant-strict-host-false-multi-org-upgrade))

### Breaking

- **Webhook deliveries no longer send `x-kilncms-signature`.**
  ([#1616](https://github.com/The-Verscienta/kiln_cms/issues/1616) · [long form](docs/changelog/v0.12.0.md#webhook-deliveries-no-longer-send-x-kilncms-signature))

- **`TENANT_STRICT_HOST=false` is no longer honoured once a second
  organization exists.**
  ([#1662](https://github.com/The-Verscienta/kiln_cms/issues/1662) · [long form](docs/changelog/v0.12.0.md#tenant-strict-host-false-no-longer-honoured))

### Added

- **`mix kiln.blocks.backfill` rewrites legacy-shaped stored blocks to the typed
  shape.**
  ([#1537](https://github.com/The-Verscienta/kiln_cms/issues/1537) · [long form](docs/changelog/v0.12.0.md#mix-kilnblocksbackfill-rewrites-legacy-shaped-stored-blocks-to-the-typed-shape))

- **Release candidates are opt-in everywhere: `mix kiln.update --pre`.**
  ([long form](docs/changelog/v0.12.0.md#release-candidates-are-opt-in-everywhere-mix-kilnupdate-pre))

- **An upgrade rehearsal runs a past release's `mix kiln.update` against the
  candidate, with a seeded database.**
  ([#1540](https://github.com/The-Verscienta/kiln_cms/issues/1540) · [long form](docs/changelog/v0.12.0.md#an-upgrade-rehearsal-runs-every-past-releases-mix-kilnupdate-against-the))

- **`mix kiln.plugins.doctor` flags a core domain missing from
  `:ash_domains`.**
  ([#1540](https://github.com/The-Verscienta/kiln_cms/issues/1540) · [long form](docs/changelog/v0.12.0.md#mix-kilnpluginsdoctor-flags-a-core-domain-missing-from-ash_domains))

### Changed

- **An unknown option to `use KilnCMS.CMS.Content` now warns at compile time
  instead of being silently ignored.**
  ([#1538](https://github.com/The-Verscienta/kiln_cms/issues/1538) · [long form](docs/changelog/v0.12.0.md#an-unknown-option-to-use-kilncmscmscontent-now-warns-at-compile-time-instead-of))

- **Public delivery, the previews and the in-context editor render from the
  typed blocks, not through the legacy block shape.**
  ([#1537](https://github.com/The-Verscienta/kiln_cms/issues/1537) · [long form](docs/changelog/v0.12.0.md#public-delivery-the-previews-and-the-in-context-editor-render-from-the-typed))

- **A block whose `migrate` steps skip a version now warns at compile time;
  from Kiln 2.0 it is an error.**
  ([#1642](https://github.com/The-Verscienta/kiln_cms/issues/1642) · [long form](docs/changelog/v0.12.0.md#a-block-whose-migrate-steps-skip-a-version-now-warns-at-compile-time))

- **Every surface carries one label: covered, internal or experimental.**
  ([#1542](https://github.com/The-Verscienta/kiln_cms/issues/1542) · [long form](docs/changelog/v0.12.0.md#every-surface-carries-one-label-covered-internal-or-experimental))

- **The content editor says Save draft and Publish now, and Visual is a
  secondary button.**
  ([#1671](https://github.com/The-Verscienta/kiln_cms/issues/1671) · [long form](docs/changelog/v0.12.0.md#the-content-editor-says-save-draft-and-publish-now))

### Fixed

- **The two-factor prompt has a labelled code field, the page's language and
  light and dark themes.**
  ([#1676](https://github.com/The-Verscienta/kiln_cms/issues/1676) · [long form](docs/changelog/v0.12.0.md#the-two-factor-prompt-has-a-labelled-code-field-the-pages-language-and-light-and))

- **The sign-in pages use the design kit, the setup wizard carries the brand,
  and the passkey button is in the page's markup.**
  ([#1681](https://github.com/The-Verscienta/kiln_cms/issues/1681) · [long form](docs/changelog/v0.12.0.md#the-sign-in-pages-use-the-design-kit-the-setup-wizard-carries-the-brand-and-the))

- **A hard line break in a paragraph, heading, quote or list item is delivered
  as `<br/>`.**
  ([#1537](https://github.com/The-Verscienta/kiln_cms/issues/1537) · [long form](docs/changelog/v0.12.0.md#a-hard-line-break-in-a-paragraph-heading-quote-or-list-item-is-delivered-as-br))

- **Paragraphs inside a quote or a list item no longer run together when saved
  as Portable Text.**
  ([#1537](https://github.com/The-Verscienta/kiln_cms/issues/1537) · [long form](docs/changelog/v0.12.0.md#paragraphs-inside-a-quote-or-a-list-item-no-longer-run-together-when-saved-as))

- **A legacy `columns` block reads as a typed `Columns` block, and an unmapped
  legacy block keeps the type name it was stored under.**
  ([#1537](https://github.com/The-Verscienta/kiln_cms/issues/1537) · [long form](docs/changelog/v0.12.0.md#a-legacy-columns-block-reads-as-a-typed-columns-block-and-an-unmapped-legacy))

- **A 429's `retry-after` is rounded up, never 0.**
  ([long form](docs/changelog/v0.12.0.md#a-429s-retry-after-is-rounded-up-never-0))

- **The audience checkboxes on `/editor/accounts` edit the site membership, not the deprecated global column.**
  ([#1646](https://github.com/The-Verscienta/kiln_cms/issues/1646) · [long form](docs/changelog/v0.12.0.md#the-audience-checkboxes-on-editor-accounts-edit-the-site-membership))

- **Paying for a membership no longer demotes a legacy editor.**
  ([#1649](https://github.com/The-Verscienta/kiln_cms/issues/1649) · [long form](docs/changelog/v0.12.0.md#paying-for-a-membership-no-longer-demotes-a-legacy-editor))

- **The block upcaster refuses a gap in the `migrate` chain instead of
  stamping the block current.**
  ([#1642](https://github.com/The-Verscienta/kiln_cms/issues/1642) · [long form](docs/changelog/v0.12.0.md#the-block-upcaster-refuses-a-gap-in-the-migrate-chain))

- **After signing in with a recovery code, you can set up a new
  authenticator.**
  ([#1675](https://github.com/The-Verscienta/kiln_cms/issues/1675) · [long form](docs/changelog/v0.12.0.md#after-signing-in-with-a-recovery-code-you-can-set-up-a-new-authenticator))

- **Public form labels are tied to their inputs, and a refused embedded
  submission offers Try again.**
  ([#1673](https://github.com/The-Verscienta/kiln_cms/issues/1673) · [long form](docs/changelog/v0.12.0.md#public-form-labels-are-tied-to-their-inputs-and-a-refused-embedded-submission))

- **A refused public form submission shows the form again, with your input
  kept and each error next to its field.**
  ([#1683](https://github.com/The-Verscienta/kiln_cms/issues/1683) · [long form](docs/changelog/v0.12.0.md#a-refused-public-form-submission-shows-the-form-again))

- **Console pages show their title, and an empty calendar or task list says
  so.**
  ([#1670](https://github.com/The-Verscienta/kiln_cms/issues/1670) · [#1672](https://github.com/The-Verscienta/kiln_cms/issues/1672) · [long form](docs/changelog/v0.12.0.md#console-pages-show-their-title-and-an-empty-calendar-or-task-list-says-so))

- **The account and membership pages show who is signed in; the sign-in
  pages have a skip target.**
  ([#1674](https://github.com/The-Verscienta/kiln_cms/issues/1674) · [long form](docs/changelog/v0.12.0.md#the-account-and-membership-pages-show-who-is-signed-in))

- **The example overlay's migrations run beside the core's.**
  ([#1540](https://github.com/The-Verscienta/kiln_cms/issues/1540) · [long form](docs/changelog/v0.12.0.md#the-example-overlays-migrations-run-beside-the-cores))

- **Ember links and labels in the console meet AA contrast; the previews wear
  the site's theme, and the public header nav is named and wraps on a phone.**
  ([#1677](https://github.com/The-Verscienta/kiln_cms/issues/1677) · [#1682](https://github.com/The-Verscienta/kiln_cms/issues/1682) · [long form](docs/changelog/v0.12.0.md#ember-links-and-labels-in-the-console-meet-aa-contrast-the-previews-wear-the))

- **A sign-in or console page opened under a locale prefix connects, and
  renders in that language.**
  ([#1699](https://github.com/The-Verscienta/kiln_cms/issues/1699) · [long form](docs/changelog/v0.12.0.md#a-sign-in-or-console-page-opened-under-a-locale-prefix-connects-and-renders))

### Security

- **Auth budgets now hold across nodes and restarts.**
  ([#1619](https://github.com/The-Verscienta/kiln_cms/issues/1619) · [long form](docs/changelog/v0.12.0.md#auth-budgets-now-hold-across-nodes-and-restarts))

- **The browser CSP's `connect-src` is `'self'` alone — no websocket to any
  other host.**
  ([#1615](https://github.com/The-Verscienta/kiln_cms/issues/1615) · [long form](docs/changelog/v0.12.0.md#the-browser-csps-connect-src-is-self-alone-no-websocket-to-any))

- **The seed script refuses a production database.**
  ([#1651](https://github.com/The-Verscienta/kiln_cms/issues/1651) · [long form](docs/changelog/v0.12.0.md#the-seed-script-refuses-a-production-database))

- **Changing your password signs out your open console tabs.**
  ([#1652](https://github.com/The-Verscienta/kiln_cms/issues/1652) · [long form](docs/changelog/v0.12.0.md#changing-your-password-signs-out-your-open-console-tabs))

- **Unsplash imports go through `SafeFetch`.**
  ([#1653](https://github.com/The-Verscienta/kiln_cms/issues/1653) · [long form](docs/changelog/v0.12.0.md#unsplash-imports-go-through-safefetch))

- **A node that missed the second organization's broadcast turns strict
  within 30 seconds, not five minutes.**
  ([#1654](https://github.com/The-Verscienta/kiln_cms/issues/1654) · [long form](docs/changelog/v0.12.0.md#org-count-recount-30-seconds))

- **Kiln warns when a multi-org deployment has no `KILN_CONSOLE_HOST`.**
  ([#1661](https://github.com/The-Verscienta/kiln_cms/issues/1661) · [long form](docs/changelog/v0.12.0.md#multi-org-without-console-host-warns))

- **A newsletter campaign is created under the sender's own authorization.**
  ([#1655](https://github.com/The-Verscienta/kiln_cms/issues/1655) · [long form](docs/changelog/v0.12.0.md#a-newsletter-campaign-is-created-under-the-senders-own-authorization))

- **The newsletter confirmation link no longer confirms on a GET.**
  ([#1664](https://github.com/The-Verscienta/kiln_cms/issues/1664) · [long form](docs/changelog/v0.12.0.md#the-newsletter-confirmation-link-no-longer-confirms-on-a-get))

- **The ActivityPub inbox checks a signature offline before it fetches the
  sender's key.**
  ([#1665](https://github.com/The-Verscienta/kiln_cms/issues/1665) · [long form](docs/changelog/v0.12.0.md#the-activitypub-inbox-checks-a-signature-offline-before-it-fetches))

### Deprecated

- **`published?:` on `use KilnCMS.CMS.Content` is deprecated, and removed at
  1.0.**
  ([#1538](https://github.com/The-Verscienta/kiln_cms/issues/1538) · [long form](docs/changelog/v0.12.0.md#published-on-use-kilncmscmscontent-is-deprecated-and-removed-at-10))

- **The `/editor/pages/:id` and `/editor/posts/:id` editor routes are
  deprecated, and removed at 1.0; use `/editor/content/page/:id` and
  `/editor/content/post/:id`.**
  ([#1538](https://github.com/The-Verscienta/kiln_cms/issues/1538) · [long form](docs/changelog/v0.12.0.md#the-editorpagesid-and-editorpostsid-editor-routes-are-deprecated-and-removed-at))

- **The `User.audiences` fallback for an account with no organization membership
  is deprecated, and removed at 1.0.**
  ([#1538](https://github.com/The-Verscienta/kiln_cms/issues/1538) · [long form](docs/changelog/v0.12.0.md#the-useraudiences-fallback-for-an-account-with-no-organization-membership-is))

- **Webhook and newsletter jobs enqueued without `org_id`, and pre-ledger
  webhook jobs, are deprecated, and not run by 1.0.**
  ([#1538](https://github.com/The-Verscienta/kiln_cms/issues/1538) · [long form](docs/changelog/v0.12.0.md#webhook-and-newsletter-jobs-enqueued-without-orgid-and-pre-ledger-webhook-jobs))

- **The legacy block bridge is deprecated for removal at 1.0:
  `KilnCMS.CMS.TypedBlocks.to_legacy/1`, `from_legacy/1`, `RichText.legacy_html`
  and the legacy `KilnCMS.CMS.Block` write shape.**
  ([#1537](https://github.com/The-Verscienta/kiln_cms/issues/1537) · [long form](docs/changelog/v0.12.0.md#the-legacy-block-bridge-is-deprecated-for-removal-at-10))

## [0.11.0] - 2026-09-26

Long form: [docs/changelog/v0.11.0.md](docs/changelog/v0.11.0.md) —
the 0.11.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **On a multi-org deployment with `EMBED_ORIGINS` unset, every cross-site form
  embed stops working on upgrade — set `EMBED_ORIGINS` first.**
  ([#1618](https://github.com/The-Verscienta/kiln_cms/issues/1618) · [long form](docs/changelog/v0.11.0.md#on-a-multi-org-deployment-with-embedorigins-unset-every-cross-site-form-embed))

### Breaking

- **Multi-org installs now cap form embeds at `EMBED_ORIGINS` unless
  `EMBED_ORIGINS_LOCKED=false`.**
  ([#1618](https://github.com/The-Verscienta/kiln_cms/issues/1618) · [long form](docs/changelog/v0.11.0.md#multi-org-installs-now-cap-form-embeds-at-embedorigins-unless))

- **Multi-org installs now refuse unknown hosts unless `TENANT_STRICT_HOST=false`.**
  ([#1547](https://github.com/The-Verscienta/kiln_cms/issues/1547) · [long form](docs/changelog/v0.11.0.md#multi-org-installs-now-refuse-unknown-hosts-unless-tenantstricthostfalse))

### Added

- **A site can offer its own single sign-on provider, honoured only for email
  domains it has verified by DNS.**
  ([#1561](https://github.com/The-Verscienta/kiln_cms/issues/1561) · [long form](docs/changelog/v0.11.0.md#a-site-can-offer-its-own-single-sign-on-provider))

- **A site can sign its push notifications with its own key, generated in the
  console.**
  ([#1560](https://github.com/The-Verscienta/kiln_cms/issues/1560) · [long form](docs/changelog/v0.11.0.md#a-site-can-sign-its-push-notifications-with-its-own-key-generated-in-the-console))

- **A site can index its content into its own Meilisearch, set from the console.**
  ([#1558](https://github.com/The-Verscienta/kiln_cms/issues/1558) · [long form](docs/changelog/v0.11.0.md#a-site-can-index-its-content-into-its-own-meilisearch-set-from-the-console))

- **A site can keep its uploads in its own object storage bucket, set from the
  console.**
  ([#1559](https://github.com/The-Verscienta/kiln_cms/issues/1559) · [long form](docs/changelog/v0.11.0.md#a-site-can-keep-its-uploads-in-its-own-object-storage-bucket-set-from-the-console))

- **A site on its own SMTP relay keeps its own bounce list.**
  ([#1562](https://github.com/The-Verscienta/kiln_cms/issues/1562) · [long form](docs/changelog/v0.11.0.md#a-site-on-its-own-smtp-relay-keeps-its-own-bounce-list))

- **A site can use its own AI provider key and models, set from the console.**
  ([#1557](https://github.com/The-Verscienta/kiln_cms/issues/1557) · [long form](docs/changelog/v0.11.0.md#a-site-can-use-its-own-ai-provider-key-and-models-set-from-the-console))

### Fixed

- **The sidebar's collapse and expand buttons name the panel they fold.**
  ([long form](docs/changelog/v0.11.0.md#the-sidebars-collapse-and-expand-buttons-name-the-panel-they-fold))

- **An open calendar no longer re-queries once per write during a bulk import.**
  ([#1336](https://github.com/The-Verscienta/kiln_cms/issues/1336) · [long form](docs/changelog/v0.11.0.md#an-open-calendar-no-longer-re-queries-once-per-write-during-a-bulk-import))

- **Sign-in and the other account pages show the site's own name and logo.**
  ([#1613](https://github.com/The-Verscienta/kiln_cms/pull/1613) · [long form](docs/changelog/v0.11.0.md#sign-in-and-the-other-account-pages-show-the-sites-own-name-and-logo))

- **A site's relay refusing its password no longer pages the operator.**
  ([#1562](https://github.com/The-Verscienta/kiln_cms/issues/1562) · [long form](docs/changelog/v0.11.0.md#a-sites-relay-refusing-its-password-no-longer-pages-the-operator))

- **A first sync of a site with never-fired content no longer fails.**
  ([#1621](https://github.com/The-Verscienta/kiln_cms/issues/1621) · [long form](docs/changelog/v0.11.0.md#a-first-sync-of-a-site-with-never-fired-content-no-longer-fails))

### Security

- **Two Hex advisories closed (`ash` 3.33.11, `lazy_html` 0.1.13); the working
  copy keeps its body through the `ash` union-comparison fix.**
  ([#1600](https://github.com/The-Verscienta/kiln_cms/issues/1600) · [long form](docs/changelog/v0.11.0.md#two-hex-advisories-closed-and-the-working-copy-survives-the-ash-fix))

## [0.10.0] - 2026-09-19

Long form: [docs/changelog/v0.10.0.md](docs/changelog/v0.10.0.md) —
the 0.10.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **Webhook signing secrets move to an encrypted column.**
  ([long form](docs/changelog/v0.10.0.md#webhook-signing-secrets-move-to-an-encrypted-column))

- **Webhook receivers should move to `x-kilncms-webhook-signature`.**
  ([long form](docs/changelog/v0.10.0.md#webhook-receivers-should-move-to-x-kilncms-webhook-signature))

- **A CDN in front of the headless API now caches anonymous JSON:API, GraphQL
  `GET` and `/api/search` responses for up to 60 seconds.**
  ([#1571](https://github.com/The-Verscienta/kiln_cms/issues/1571) · [long form](docs/changelog/v0.10.0.md#a-cdn-in-front-of-the-headless-api-now-caches-anonymous-jsonapi-graphql-get-and))

- **Rotating `SECRET_KEY_BASE` keeps stored keys now, if the steps run in
  order.**
  ([#1487](https://github.com/The-Verscienta/kiln_cms/issues/1487) · [long form](docs/changelog/v0.10.0.md#rotating-secretkeybase-keeps-stored-keys-now-if-the-steps-run-in-order))

### Breaking

- **Headless slug lookups now answer a missing translation from the site's
  fallback chain, and an unsupported locale is a `400`.**
  ([#1579](https://github.com/The-Verscienta/kiln_cms/pull/1579) · [long form](docs/changelog/v0.10.0.md#headless-slug-lookups-now-answer-a-missing-translation-from-the-sites-fallback))

- **Some GraphQL queries that ran before are now refused as too costly, and a
  refused introspection query gets a GraphQL error instead of a 403.**
  ([long form](docs/changelog/v0.10.0.md#some-graphql-queries-that-ran-before-are-now-refused-as-too-costly-and-a))

### Added

- **`GET /api/sync`: a delta API that sees deletions.**
  ([#1581](https://github.com/The-Verscienta/kiln_cms/pull/1581) · [long form](docs/changelog/v0.10.0.md#get-apisync-a-delta-api-that-sees-deletions))

- **Locale fallback chains (`fr-CA → fr → en`), per site, on every delivery
  surface.**
  ([#1579](https://github.com/The-Verscienta/kiln_cms/pull/1579) · [long form](docs/changelog/v0.10.0.md#locale-fallback-chains-fr-ca-fr-en-per-site-on-every-delivery-surface))

- **Webhooks announce a document's whole lifecycle: `created`, `archived`,
  `deleted` and `restored`.**
  ([long form](docs/changelog/v0.10.0.md#webhooks-announce-a-documents-whole-lifecycle-created-archived-deleted-and))

- **Timestamped webhook signatures and a stable delivery id.**
  ([long form](docs/changelog/v0.10.0.md#timestamped-webhook-signatures-and-a-stable-delivery-id))

- **Conditional writes on the headless API: `ETag`, `If-Match` and
  `expectedLockVersion`.**
  ([long form](docs/changelog/v0.10.0.md#conditional-writes-on-the-headless-api-etag-if-match-and-expectedlockversion))

- **Anonymous JSON:API, GraphQL and search reads are CDN-cacheable, with a body
  ETag and 304s.**
  ([#1571](https://github.com/The-Verscienta/kiln_cms/issues/1571) · [long form](docs/changelog/v0.10.0.md#anonymous-jsonapi-graphql-and-search-reads-are-cdn-cacheable-with-a-body-etag))

- **Optional CDN purge on publish (`KILN_CDN_PURGE_URL`).**
  ([#1571](https://github.com/The-Verscienta/kiln_cms/issues/1571) · [long form](docs/changelog/v0.10.0.md#optional-cdn-purge-on-publish-kilncdnpurgeurl))

- **The official SDKs write, speak GraphQL, and are ready to publish.**
  ([#330](https://github.com/The-Verscienta/kiln_cms/issues/330) · [long form](docs/changelog/v0.10.0.md#the-official-sdks-write-speak-graphql-and-are-ready-to-publish))

- **Rotating `SECRET_KEY_BASE` no longer loses database-stored keys.**
  ([#1487](https://github.com/The-Verscienta/kiln_cms/issues/1487) · [long form](docs/changelog/v0.10.0.md#rotating-secretkeybase-no-longer-loses-database-stored-keys))

- **A site's ActivityPub actor can be re-keyed.**
  ([#1487](https://github.com/The-Verscienta/kiln_cms/issues/1487) · [long form](docs/changelog/v0.10.0.md#a-sites-activitypub-actor-can-be-re-keyed))

- **A site can send its mail through its own SMTP relay, set from the console.**
  ([#1322](https://github.com/The-Verscienta/kiln_cms/issues/1322) · [long form](docs/changelog/v0.10.0.md#a-site-can-send-its-mail-through-its-own-smtp-relay-set-from-the-console))

- **`Idempotency-Key` on the headless writes.**
  ([long form](docs/changelog/v0.10.0.md#idempotency-key-on-the-headless-writes))

- **Memberships can notify other systems: `membership.activated` and
  `membership.canceled` webhook events.**
  ([#334](https://github.com/The-Verscienta/kiln_cms/issues/334) · [long form](docs/changelog/v0.10.0.md#memberships-can-notify-other-systems-membershipactivated-and-membershipcanceled))

- **On-the-fly image transforms: `GET /media/:id/t/:ops`.**
  ([#1584](https://github.com/The-Verscienta/kiln_cms/pull/1584) · [long form](docs/changelog/v0.10.0.md#on-the-fly-image-transforms-get-mediaidtops))

- **One-click deploy templates for Render, Railway, Fly.io and DigitalOcean.**
  ([#1529](https://github.com/The-Verscienta/kiln_cms/issues/1529) · [long form](docs/changelog/v0.10.0.md#one-click-deploy-templates-for-render-railway-flyio-and-digitalocean))

- **`KILN_MEDIA_ROOT`: a stable directory for local media.**
  ([#1529](https://github.com/The-Verscienta/kiln_cms/issues/1529) · [long form](docs/changelog/v0.10.0.md#kilnmediaroot-a-stable-directory-for-local-media))

- **Share a draft: *Copy preview link* in the editor, and a preview-token API.**
  ([long form](docs/changelog/v0.10.0.md#share-a-draft-copy-preview-link-in-the-editor-and-a-preview-token-api))

- **The visual-editing bridge takes a preview token instead of an API key.**
  ([long form](docs/changelog/v0.10.0.md#the-visual-editing-bridge-takes-a-preview-token-instead-of-an-api-key))

- **Upload media over the API: `POST /api/media`, URL imports, presigned direct
  uploads, metadata `PATCH`, and SDK support.**
  ([#1576](https://github.com/The-Verscienta/kiln_cms/pull/1576) · [long form](docs/changelog/v0.10.0.md#upload-media-over-the-api))

- **Version history over the API.**
  ([#1574](https://github.com/The-Verscienta/kiln_cms/pull/1574) · [long form](docs/changelog/v0.10.0.md#version-history-over-the-api))

- **Content releases are readable over JSON:API.**
  ([#500](https://github.com/The-Verscienta/kiln_cms/issues/500) · [long form](docs/changelog/v0.10.0.md#content-releases-are-readable-over-jsonapi))

- **The GraphQL schema and the OpenAPI document are committed, and a production
  site hands its own to an API key.**
  ([#567](https://github.com/The-Verscienta/kiln_cms/issues/567), [#1567](https://github.com/The-Verscienta/kiln_cms/issues/1567) · [long form](docs/changelog/v0.10.0.md#the-graphql-schema-and-the-openapi-document-are-committed-and-a-production-site))

- **An opt-in Prometheus endpoint for the app's metrics.**
  ([#1362](https://github.com/The-Verscienta/kiln_cms/issues/1362) · [long form](docs/changelog/v0.10.0.md#an-opt-in-prometheus-endpoint-for-the-apps-metrics))

### Changed

- **The content list says an item's status in words; the trigram glyph is
  opt-in.**
  ([#1323](https://github.com/The-Verscienta/kiln_cms/issues/1323) · [long form](docs/changelog/v0.10.0.md#the-content-list-says-an-items-status-in-words-the-trigram-glyph-is-opt-in))

- **The dependency audit also reads Hex's own advisory feed.**
  ([#1553](https://github.com/The-Verscienta/kiln_cms/issues/1553) · [long form](docs/changelog/v0.10.0.md#the-dependency-audit-also-reads-hexs-own-advisory-feed))

- **String lengths are counted in codepoints, as Postgres counts them.**
  ([#1553](https://github.com/The-Verscienta/kiln_cms/issues/1553) · [long form](docs/changelog/v0.10.0.md#string-lengths-are-counted-in-codepoints-as-postgres-counts-them))

### Fixed

- **A preview link shows a live document's unpublished edits, and works for
  admin-defined types.**
  ([long form](docs/changelog/v0.10.0.md#a-preview-link-shows-the-working-copy-and-works-for-admin-defined-types))

- **A delivery that fails on an unreadable signing key now says so.**
  ([#1487](https://github.com/The-Verscienta/kiln_cms/issues/1487) · [long form](docs/changelog/v0.10.0.md#a-delivery-that-fails-on-an-unreadable-signing-key-now-says-so))

- **A relay refusing the operator's password no longer suppresses every
  recipient.**
  ([long form](docs/changelog/v0.10.0.md#a-relay-refusing-the-operators-password-no-longer-suppresses-every-recipient))

- **`mix setup` stops early, with the real reason, when the checkout's path has
  a space.**
  ([#1321](https://github.com/The-Verscienta/kiln_cms/issues/1321) · [long form](docs/changelog/v0.10.0.md#mix-setup-stops-early-with-the-real-reason-when-the-checkouts-path-has-a-space))

- **Buttons, links, badges and fields that rendered unstyled now look like what
  they are.**
  ([#1531](https://github.com/The-Verscienta/kiln_cms/issues/1531) · [long form](docs/changelog/v0.10.0.md#buttons-links-badges-and-fields-that-rendered-unstyled-now-look-like-what-they))

- **A PaaS health check no longer gets a redirect, and `PHX_HOST` falls back to
  the platform's hostname.**
  ([#1529](https://github.com/The-Verscienta/kiln_cms/issues/1529) · [long form](docs/changelog/v0.10.0.md#a-paas-health-check-no-longer-gets-a-redirect-and-phxhost-falls-back-to-the))

### Security

- **Point-in-time reads (`?as_of=`) apply the passphrase lock and the audience
  as live delivery does.**
  ([#496](https://github.com/The-Verscienta/kiln_cms/issues/496), [#1032](https://github.com/The-Verscienta/kiln_cms/issues/1032) · [long form](docs/changelog/v0.10.0.md#point-in-time-reads-asof-apply-the-passphrase-lock-and-the-audience-as-live))

- **A request on a host that names no site no longer reads the database for the
  default site every time.**
  ([#1580](https://github.com/The-Verscienta/kiln_cms/pull/1580) · [long form](docs/changelog/v0.10.0.md#a-request-on-a-host-that-names-no-site-no-longer-reads-the-database-for-the))

- **Webhook signing secrets are encrypted at rest.**
  ([long form](docs/changelog/v0.10.0.md#webhook-signing-secrets-are-encrypted-at-rest))

- **Every advisory published against the 0.9.0 dependency set is fixed,
  including six CRITICAL in `ash_authentication`.**
  ([#1553](https://github.com/The-Verscienta/kiln_cms/issues/1553) · [long form](docs/changelog/v0.10.0.md#every-advisory-published-against-the-090-dependency-set-is-fixed-including-six))

- **`mint` 1.10.1 closes a response-smuggling advisory in its HTTP/1 chunked
  parser (EEF-CVE-2026-82672, MEDIUM).**
  ([#1586](https://github.com/The-Verscienta/kiln_cms/pull/1586) · [long form](docs/changelog/v0.10.0.md#mint-1101-closes-a-response-smuggling-advisory-in-its-http1-chunked-parser-eef))

- **`/ws/gql` runs under the same cost limits as `/gql`, batches are counted per
  operation, and introspection is refused however a document arrives.**
  ([long form](docs/changelog/v0.10.0.md#wsgql-runs-under-the-same-cost-limits-as-gql-batches-are-counted-per-operation))

- **Each document sent over `/ws/gql` now counts against the `:gql` rate limit,
  and a malformed document no longer strips a GraphQL socket of its tenant and
  actor.**
  ([long form](docs/changelog/v0.10.0.md#each-document-sent-over-wsgql-now-counts-against-the-gql-rate-limit-and-a))

## [0.9.0] - 2026-09-18

Long form: [docs/changelog/v0.9.0.md](docs/changelog/v0.9.0.md) —
the 0.9.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **Semantic search now needs an image built with `KILN_ML=1`.**
  ([#1474](https://github.com/The-Verscienta/kiln_cms/issues/1474) · [long form](docs/changelog/v0.9.0.md#semantic-search-now-needs-an-image-built-with-kilnml1-upgrading))

- **Existing accounts keep the full sidebar; new ones start on Essentials.**
  ([long form](docs/changelog/v0.9.0.md#sidebar-presets-essentials-and-everything-upgrading))

### Added

- **The sidebar's "Tasks" item shows how many of your tasks are open.**
  ([#1525](https://github.com/The-Verscienta/kiln_cms/issues/1525) · [long form](docs/changelog/v0.9.0.md#the-sidebars-tasks-item-shows-how-many-of-your-tasks-are-open))

- **The fields admin explains each field type under its picker.**
  ([#1512](https://github.com/The-Verscienta/kiln_cms/issues/1512) · [long form](docs/changelog/v0.9.0.md#the-fields-admin-explains-each-field-type-under-its-picker))

- **A custom field can be added to several content types at once, and its
  machine name fills itself in.**
  ([#1511](https://github.com/The-Verscienta/kiln_cms/issues/1511) · [long form](docs/changelog/v0.9.0.md#a-custom-field-can-be-added-to-several-content-types-at-once-and-its-machine))

- **Media sideloading can be tested without the network.**
  ([#487](https://github.com/The-Verscienta/kiln_cms/issues/487) · [long form](docs/changelog/v0.9.0.md#media-sideloading-can-be-tested-without-the-network))

- **Sidebar presets: Essentials and Everything.**
  ([#1496](https://github.com/The-Verscienta/kiln_cms/issues/1496) · [long form](docs/changelog/v0.9.0.md#sidebar-presets-essentials-and-everything))

- **A Configure hub at `/editor/configure`.**
  ([#1319](https://github.com/The-Verscienta/kiln_cms/issues/1319) · [long form](docs/changelog/v0.9.0.md#a-configure-hub-at-editorconfigure))

- **Notifications are persisted, not only mailed.**
  ([#1472](https://github.com/The-Verscienta/kiln_cms/issues/1472) · [long form](docs/changelog/v0.9.0.md#notifications-are-persisted-not-only-mailed))

- **The editor says when a heading's `#link` gets a number.**
  ([#1439](https://github.com/The-Verscienta/kiln_cms/pull/1439) · [long form](docs/changelog/v0.9.0.md#the-editor-says-when-a-headings-link-gets-a-number))

- **`/editor/inbox`.**
  ([#1472](https://github.com/The-Verscienta/kiln_cms/issues/1472) · [long form](docs/changelog/v0.9.0.md#editorinbox))

- **A notification bell in the console top bar**, on every `/editor/*` page.
  ([#1478](https://github.com/The-Verscienta/kiln_cms/issues/1478) · [long form](docs/changelog/v0.9.0.md#a-notification-bell-in-the-console-top-bar-on-every-editor-page-an-unread-badge))

### Changed

- **Keyword search matches the last word as a prefix.** "huang lia" finds
  Huang Lian; finished words still rank first.
  ([#1509](https://github.com/The-Verscienta/kiln_cms/issues/1509) · [long form](docs/changelog/v0.9.0.md#keyword-search-matches-the-last-word-as-a-prefix))

- **"New page" no longer writes a row until you start writing.** The draft is
  created on the first title keystroke or Save.
  ([#1497](https://github.com/The-Verscienta/kiln_cms/issues/1497) · [long form](docs/changelog/v0.9.0.md#new-page-no-longer-writes-a-row-until-you-start-writing))

- **The editor opens on the title and the canvas.** Slug, path alias and
  redirects moved to Settings → URL; "Edit URL" under the title jumps there.
  ([#1495](https://github.com/The-Verscienta/kiln_cms/issues/1495) · [long form](docs/changelog/v0.9.0.md#the-editor-opens-on-the-title-and-the-canvas))

- **Home says what the site holds, asks how you publish, and doesn't alarm on day one.**
  ([#1493](https://github.com/The-Verscienta/kiln_cms/issues/1493) · [long form](docs/changelog/v0.9.0.md#home-says-what-the-site-holds-asks-how-you-publish-and-doesnt-alarm-on-day-one))

- **The ML stack behind semantic search is now opt-in (`KILN_ML=1`).**
  ([#1474](https://github.com/The-Verscienta/kiln_cms/issues/1474) · [long form](docs/changelog/v0.9.0.md#the-ml-stack-behind-semantic-search-is-now-opt-in-kilnml1))

- **A temporary role is applied where a tier is decided; `role` on a read is
  always the standing tier.**
  ([#1462](https://github.com/The-Verscienta/kiln_cms/issues/1462) · [long form](docs/changelog/v0.9.0.md#a-temporary-role-is-applied-where-a-tier-is-decided-role-on-a-read-is-always))

- **Account removal no longer scans every admin-defined entry per type** —
  `entries.author_id` is indexed.
  ([#1462](https://github.com/The-Verscienta/kiln_cms/issues/1462))

- **`config/runtime.exs` is now an index, not a 1,523-line file.**
  ([#1476](https://github.com/The-Verscienta/kiln_cms/issues/1476) · [long form](docs/changelog/v0.9.0.md#configruntimeexs-is-now-an-index-not-a-1523-line-file))

- **`docs/environment-variables.md` and `.env.example` lead with the short
  list.**
  ([#1476](https://github.com/The-Verscienta/kiln_cms/issues/1476) · [long form](docs/changelog/v0.9.0.md#docsenvironment-variablesmd-and-envexample-lead-with-the-short-list))

- **The stock front page now renders in the public delivery chrome.**
  ([#1461](https://github.com/The-Verscienta/kiln_cms/issues/1461) · [long form](docs/changelog/v0.9.0.md#the-stock-front-page-now-renders-in-the-public-delivery-chrome))

- **The public search form has a submit button.**
  ([#1461](https://github.com/The-Verscienta/kiln_cms/issues/1461) · [long form](docs/changelog/v0.9.0.md#the-public-search-form-has-a-submit-button))

- **The product name is spelled `KilnCMS` everywhere.**
  ([#1461](https://github.com/The-Verscienta/kiln_cms/issues/1461) · [long form](docs/changelog/v0.9.0.md#the-product-name-is-spelled-kilncms-everywhere))

- **The docs publisher no longer installs `earmark`.**
  ([#1452](https://github.com/The-Verscienta/kiln_cms/issues/1452) · [long form](docs/changelog/v0.9.0.md#the-docs-publisher-no-longer-installs-earmark))

- **Workflow and task notifications now dispatch after the write commits.**
  ([#1472](https://github.com/The-Verscienta/kiln_cms/issues/1472) · [long form](docs/changelog/v0.9.0.md#workflow-and-task-notifications-now-dispatch-after-the-write-commits))

- **A secrets-rotation runbook**,
  [`docs/secrets-rotation.md`](docs/secrets-rotation.md), closing residual risk
  12 in `docs/threat-model.md`.
  ([#1304](https://github.com/The-Verscienta/kiln_cms/issues/1304) · [long form](docs/changelog/v0.9.0.md#a-secrets-rotation-runbook-docssecrets-rotationmddocssecrets-rotationmd-closing))

- **`/editor/accounts` — the instance-wide account register.**
  ([#1462](https://github.com/The-Verscienta/kiln_cms/issues/1462) · [long form](docs/changelog/v0.9.0.md#editoraccounts-the-instance-wide-account-register))

- **Temporary roles that expire on their own.**
  ([#1462](https://github.com/The-Verscienta/kiln_cms/issues/1462) · [long form](docs/changelog/v0.9.0.md#temporary-roles-that-expire-on-their-own))

- **Admin-initiated password resets.**
  ([#1462](https://github.com/The-Verscienta/kiln_cms/issues/1462) · [long form](docs/changelog/v0.9.0.md#admin-initiated-password-resets))

- **Account removal with a content disposition.**
  ([#1462](https://github.com/The-Verscienta/kiln_cms/issues/1462) · [long form](docs/changelog/v0.9.0.md#account-removal-with-a-content-disposition))

- **A guard on the last admin.**
  ([#1462](https://github.com/The-Verscienta/kiln_cms/issues/1462) · [long form](docs/changelog/v0.9.0.md#a-guard-on-the-last-admin))

- **`KilnCMS.Accounts.Checks.PlatformAdmin` replaces
  `actor_attribute_equals(:role, :admin)`** on every platform resource.
  ([#1462](https://github.com/The-Verscienta/kiln_cms/issues/1462) · [long form](docs/changelog/v0.9.0.md#kilncmsaccountschecksplatformadmin-replaces-actorattributeequalsrole-admin-on))

- **Erasure revokes API keys.**
  ([#1462](https://github.com/The-Verscienta/kiln_cms/issues/1462) · [long form](docs/changelog/v0.9.0.md#erasure-revokes-api-keys))

- **`ContentTypes.count!/2`** — the count `list!/2` would return rows for,
  without the rows, for compiled and dynamic types alike.
  ([#1462](https://github.com/The-Verscienta/kiln_cms/issues/1462))

- **The release image is published to GHCR on every version tag.**
  ([#1328](https://github.com/The-Verscienta/kiln_cms/issues/1328) · [long form](docs/changelog/v0.9.0.md#the-release-image-is-published-to-ghcr-on-every-version-tag))

- **`.github/SUPPORT.md`, and a "Status & maturity" section at the top of the
  README.**
  ([#1328](https://github.com/The-Verscienta/kiln_cms/issues/1328) · [long form](docs/changelog/v0.9.0.md#githubsupportmd-and-a-status-maturity-section-at-the-top-of-the-readme))

- **`docs/overlay-contract.md` — what a downstream overlay may rely on across
  releases.**
  ([#452](https://github.com/The-Verscienta/kiln_cms/issues/452), [#459](https://github.com/The-Verscienta/kiln_cms/issues/459), [#488](https://github.com/The-Verscienta/kiln_cms/issues/488), [#504](https://github.com/The-Verscienta/kiln_cms/issues/504), [#1328](https://github.com/The-Verscienta/kiln_cms/issues/1328) · [long form](docs/changelog/v0.9.0.md#docsoverlay-contractmd-what-a-downstream-overlay-may-rely-on-across-releases))

- **`Kiln.FieldType.parse_float/1` — a covered numeric parse for a custom field
  type's `cast/2`.**
  ([#1456](https://github.com/The-Verscienta/kiln_cms/issues/1456) · [long form](docs/changelog/v0.9.0.md#kilnfieldtypeparsefloat1-a-covered-numeric-parse-for-a-custom-field-types-cast2))

- **The in-tree example overlay no longer reaches past the overlay contract.**
  ([#1456](https://github.com/The-Verscienta/kiln_cms/issues/1456) · [long form](docs/changelog/v0.9.0.md#the-in-tree-example-overlay-no-longer-reaches-past-the-overlay-contract))

- **`docs/overlay-contract.md` says why the example's `:test` plugin list names
  a core fixture.**
  ([#1328](https://github.com/The-Verscienta/kiln_cms/issues/1328) · [long form](docs/changelog/v0.9.0.md#docsoverlay-contractmd-says-why-the-examples-test-plugin-list-names-a-core))

- **The Configure sidebar is sections, and ⌘K finds settings screens.**
  ([#1319](https://github.com/The-Verscienta/kiln_cms/issues/1319) · [long form](docs/changelog/v0.9.0.md#the-configure-sidebar-is-sections-and-k-finds-settings-screens))

- **`CHANGELOG.md` is a summary, and the reasoning moved to `docs/changelog/`
  and `docs/decisions/`**.
  ([#1325](https://github.com/The-Verscienta/kiln_cms/issues/1325) · [long form](docs/changelog/v0.9.0.md#changelogmd-is-a-summary-and-the-reasoning-moved-to-docschangelog-and))

- **The coverage floor moves 82.7 → 85.8.**
  ([#1526](https://github.com/The-Verscienta/kiln_cms/issues/1526) · [long form](docs/changelog/v0.9.0.md#the-coverage-floor-moves-827-to-858))

### Fixed

- **The console's mobile nav drawer announces itself, takes the keyboard, and
  closes when it takes you somewhere.**
  ([#1523](https://github.com/The-Verscienta/kiln_cms/issues/1523) · [long form](docs/changelog/v0.9.0.md#the-consoles-mobile-nav-drawer-announces-itself-takes-the-keyboard-and-closes))

- **A failed S3 multipart upload is aborted instead of left on the bucket.**
  ([#494](https://github.com/The-Verscienta/kiln_cms/issues/494) · [long form](docs/changelog/v0.9.0.md#a-failed-s3-multipart-upload-is-aborted-instead-of-left-on-the-bucket))

- **The kilncms.dev docs publisher works again, and CI proves it.**
  ([#1515](https://github.com/The-Verscienta/kiln_cms/issues/1515) · [long form](docs/changelog/v0.9.0.md#the-kilncmsdev-docs-publisher-works-again-and-ci-proves-it))

- **Task emails for content of a deleted content type are sent instead of
  crashing the mail job.**
  ([#1320](https://github.com/The-Verscienta/kiln_cms/issues/1320))

- **`mix kiln.changelog --verify` no longer reports a loss for a pull request
  `--condense` credited.**
  ([#1504](https://github.com/The-Verscienta/kiln_cms/issues/1504) · [long form](docs/changelog/v0.9.0.md#mix-kiln-changelog-verify-no-longer-reports-a-loss-for-a-credited-pull-request))

- **`mix kiln.changelog --condense` no longer breaks on a release where two
  summaries link one long form.**
  ([#1503](https://github.com/The-Verscienta/kiln_cms/issues/1503) · [long form](docs/changelog/v0.9.0.md#mix-kiln-changelog-condense-no-longer-breaks-on-a-shared-long-form))

- **A menu item's Edit form no longer shares input ids with the Add form.**
  ([#1501](https://github.com/The-Verscienta/kiln_cms/issues/1501) · [long form](docs/changelog/v0.9.0.md#a-menu-items-edit-form-no-longer-shares-input-ids-with-the-add-form))

- **Editing a live page's body no longer blanks its title or strands the change in the working copy.**
  ([#1506](https://github.com/The-Verscienta/kiln_cms/issues/1506) · [long form](docs/changelog/v0.9.0.md#editing-a-live-pages-body-no-longer-blanks-its-title))

- **Notification bell and inbox fixes from review: items mark read, entry links resolve, erasure reaches inboxes.**
  ([#1498](https://github.com/The-Verscienta/kiln_cms/issues/1498) · [long form](docs/changelog/v0.9.0.md#notification-bell-and-inbox-fixes-from-review))

- **Five editor-console rough edges a first-time user hit.**
  ([#1494](https://github.com/The-Verscienta/kiln_cms/issues/1494) · [long form](docs/changelog/v0.9.0.md#five-editor-console-rough-edges-a-first-time-user-hit))

- **`mix docs` "View Source" links point at the release tag, not `main`.**
  ([#1450](https://github.com/The-Verscienta/kiln_cms/issues/1450) · [long form](docs/changelog/v0.9.0.md#mix-docs-view-source-links-point-at-the-release-tag-not-main))

- **A `.md` file that opens with an HTML comment keeps its title.**
  ([#1455](https://github.com/The-Verscienta/kiln_cms/issues/1455) · [long form](docs/changelog/v0.9.0.md#a-md-file-that-opens-with-an-html-comment-keeps-its-title))

- **The content-cache metric no longer inverts during a stampede, and a Courier
  failure no longer amplifies one.**
  ([#1475](https://github.com/The-Verscienta/kiln_cms/issues/1475) · [long form](docs/changelog/v0.9.0.md#the-content-cache-metric-no-longer-inverts-during-a-stampede-and-a-courier))

- **An arrow key can no longer walk a calendar chip off the grid it is drawn
  on.**
  ([#1384](https://github.com/The-Verscienta/kiln_cms/issues/1384) · [long form](docs/changelog/v0.9.0.md#an-arrow-key-can-no-longer-walk-a-calendar-chip-off-the-grid-it-is-drawn-on))

- **An HTML comment in imported Markdown is no longer published as prose.**
  ([#1454](https://github.com/The-Verscienta/kiln_cms/issues/1454) · [long form](docs/changelog/v0.9.0.md#an-html-comment-in-imported-markdown-is-no-longer-published-as-prose))

- **Links to a `README.md` from a guide pointed at the wrong README.**
  ([#1464](https://github.com/The-Verscienta/kiln_cms/issues/1464) · [long form](docs/changelog/v0.9.0.md#links-to-a-readmemd-from-a-guide-pointed-at-the-wrong-readme))

- **Both password forms check the confirmation as you type.**
  ([#1446](https://github.com/The-Verscienta/kiln_cms/issues/1446) · [long form](docs/changelog/v0.9.0.md#both-password-forms-check-the-confirmation-as-you-type))

- **The new-password button says "Change password".**
  ([#1451](https://github.com/The-Verscienta/kiln_cms/issues/1451) · [long form](docs/changelog/v0.9.0.md#the-new-password-button-says-change-password))

- **With every-write anchoring on, a system-actor write no longer crashes in
  `AnchorVersion`; its anchor is attributed to `actor_id: nil`.**
  ([#1402](https://github.com/The-Verscienta/kiln_cms/issues/1402), [#910](https://github.com/The-Verscienta/kiln_cms/issues/910))

- **A system-actor publish or membership transition no longer crashes on the
  actor's missing `:id`; it is attributed to `actor_id: nil`.**
  ([#1402](https://github.com/The-Verscienta/kiln_cms/issues/1402), [#1486](https://github.com/The-Verscienta/kiln_cms/issues/1486))

- **The console sidebar no longer slides in with its labels cropped, and wide
  content no longer scrolls the whole console sideways.**
  ([#1499](https://github.com/The-Verscienta/kiln_cms/issues/1499) · [long form](docs/changelog/v0.9.0.md#the-console-sidebar-no-longer-slides-in-with-its-labels-cropped))

- **`/developers` no longer links to a Swagger UI and OpenAPI spec that 404,
  and the GraphiQL playground is reachable in dev again.**
  ([#1492](https://github.com/The-Verscienta/kiln_cms/issues/1492) · [long form](docs/changelog/v0.9.0.md#developers-no-longer-links-to-a-swagger-ui-and-openapi-spec-that-404))

- **`mix kiln.export.content` refuses a `--state` it does not know.**
  ([#1510](https://github.com/The-Verscienta/kiln_cms/issues/1510) · [long form](docs/changelog/v0.9.0.md#mix-kiln-export-content-refuses-a-state-it-does-not-know))

- **A content export holds every record, and an import restores each in its
  own state.**
  ([#1510](https://github.com/The-Verscienta/kiln_cms/issues/1510) · [long form](docs/changelog/v0.9.0.md#a-content-export-holds-every-record-and-restores-each-in-its-own-state))

- **An import report says when a record landed but not as the source had it.**
  ([#1514](https://github.com/The-Verscienta/kiln_cms/issues/1514) · [long form](docs/changelog/v0.9.0.md#an-import-report-says-when-a-record-landed-but-not-as-the-source-had-it))

### Security

- **The session cookie's signing and encryption salts can be set per
  deployment.**
  ([#1326](https://github.com/The-Verscienta/kiln_cms/issues/1326) · [long form](docs/changelog/v0.9.0.md#the-session-cookies-signing-and-encryption-salts-can-be-set-per-deployment))

- **A system actor, so internal callers run under the policies instead of around
  them.**
  ([#1402](https://github.com/The-Verscienta/kiln_cms/issues/1402) · [long form](docs/changelog/v0.9.0.md#a-system-actor-so-internal-callers-run-under-the-policies-instead-of-around-them))

- **The firing path runs under the policies.**
  ([#1402](https://github.com/The-Verscienta/kiln_cms/issues/1402) · [long form](docs/changelog/v0.9.0.md#the-firing-path-runs-under-the-policies))

- **The semantic index runs under its policies.**
  ([#1402](https://github.com/The-Verscienta/kiln_cms/issues/1402) · [long form](docs/changelog/v0.9.0.md#the-semantic-index-runs-under-its-policies))

- **Editorial automation runs under the policies.**
  ([#1402](https://github.com/The-Verscienta/kiln_cms/issues/1402) · [long form](docs/changelog/v0.9.0.md#editorial-automation-runs-under-the-policies))

- **Billing and the newsletter tier sync run under the policies.**
  ([#1329](https://github.com/The-Verscienta/kiln_cms/issues/1329), [#1402](https://github.com/The-Verscienta/kiln_cms/issues/1402) · [long form](docs/changelog/v0.9.0.md#billing-and-the-newsletter-tier-sync-run-under-the-policies))

- **`mix kiln.authz.check` now gates all of `lib/`.**
  ([#1402](https://github.com/The-Verscienta/kiln_cms/issues/1402) · [long form](docs/changelog/v0.9.0.md#mix-kilnauthzcheck-now-gates-all-of-lib))

- **Firing no longer fails, or mints an unattributed anchor, with every-write
  anchoring on.**
  ([#910](https://github.com/The-Verscienta/kiln_cms/issues/910) · [long form](docs/changelog/v0.9.0.md#firing-no-longer-fails-or-mints-an-unattributed-anchor-with-every-write))

## [0.8.0] - 2026-09-11

Long form: [docs/changelog/v0.8.0.md](docs/changelog/v0.8.0.md) —
the 0.8.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- Six migrations ship with this release, all additive; they run on boot.
  ([long form](docs/changelog/v0.8.0.md#six-migrations-ship-with-this-release-all-additive-they-run-on-boot))

- **Run `mix kiln.embed_all` once if semantic search is on.**
  ([long form](docs/changelog/v0.8.0.md#run-mix-kilnembedall-once-if-semantic-search-is-on))

- **Demo mode is new, opt-in, and destructive where it is on.**
  ([long form](docs/changelog/v0.8.0.md#demo-mode-is-new-opt-in-and-destructive-where-it-is-on))

### Breaking

- **Editors cannot publish until you say so, and a scheduled date now needs the
  same permission.**
  ([long form](docs/changelog/v0.8.0.md#editors-cannot-publish-until-you-say-so-and-a-scheduled-date-now-needs-the-same))

### Added

- **`docs/multi-tenancy.md`** — the isolation model in one place: host → org
  resolution, the default org, `TENANT_STRICT_HOST`, compile-time strict
  tenancy, and what is and isn't per-org.
  ([#1313](https://github.com/The-Verscienta/kiln_cms/issues/1313))

- **`monograph` public theme preset.**
  ([#1442](https://github.com/The-Verscienta/kiln_cms/issues/1442) · [long form](docs/changelog/v0.8.0.md#monograph-public-theme-preset))

- **`/api/json/type-definitions` — headless discovery of dynamic content
  types.**
  ([#1433](https://github.com/The-Verscienta/kiln_cms/issues/1433) · [long form](docs/changelog/v0.8.0.md#apijsontype-definitions-headless-discovery-of-dynamic-content-types))

- **Markdown becomes structured content: paste it, import a `.md` file, or write
  it through the API.**
  ([#1435](https://github.com/The-Verscienta/kiln_cms/issues/1435) · [long form](docs/changelog/v0.8.0.md#markdown-becomes-structured-content-paste-it-import-a-md-file-or-write-it))

- **The content editor lists the redirects standing under a record's address.**
  ([#1419](https://github.com/The-Verscienta/kiln_cms/issues/1419) · [long form](docs/changelog/v0.8.0.md#the-content-editor-lists-the-redirects-standing-under-a-records-address))

- **A working copy for live content (docs/working-copy.md).**
  ([#1423](https://github.com/The-Verscienta/kiln_cms/issues/1423) · [long form](docs/changelog/v0.8.0.md#a-working-copy-for-live-content-docsworking-copymd))

- **Field-lock takeover in the content editor.**
  ([#1422](https://github.com/The-Verscienta/kiln_cms/issues/1422) · [long form](docs/changelog/v0.8.0.md#field-lock-takeover-in-the-content-editor))

- **Hybrid search fuses a tag leg.**
  ([#1424](https://github.com/The-Verscienta/kiln_cms/issues/1424) · [long form](docs/changelog/v0.8.0.md#hybrid-search-fuses-a-tag-leg))

- **Search finds a record by its other names.**
  ([#1421](https://github.com/The-Verscienta/kiln_cms/issues/1421) · [long form](docs/changelog/v0.8.0.md#search-finds-a-record-by-its-other-names))

- **Hybrid search fuses a block leg.**
  ([#1417](https://github.com/The-Verscienta/kiln_cms/issues/1417) · [long form](docs/changelog/v0.8.0.md#hybrid-search-fuses-a-block-leg))

- **Paste or drop a picture straight into the body.**
  ([#1416](https://github.com/The-Verscienta/kiln_cms/issues/1416) · [long form](docs/changelog/v0.8.0.md#paste-or-drop-a-picture-straight-into-the-body))

- **A quiet-line watchdog for the editor.**
  ([#1416](https://github.com/The-Verscienta/kiln_cms/issues/1416) · [long form](docs/changelog/v0.8.0.md#a-quiet-line-watchdog-for-the-editor))

- **A path from `/setup` to a published home page.**
  ([#1426](https://github.com/The-Verscienta/kiln_cms/issues/1426) · [long form](docs/changelog/v0.8.0.md#a-path-from-setup-to-a-published-home-page))

- **Workflow refusals say why.**
  ([#1426](https://github.com/The-Verscienta/kiln_cms/issues/1426) · [long form](docs/changelog/v0.8.0.md#workflow-refusals-say-why))

- **Editors can publish, if the site allows it.**
  ([#1426](https://github.com/The-Verscienta/kiln_cms/issues/1426) · [long form](docs/changelog/v0.8.0.md#editors-can-publish-if-the-site-allows-it))

- **A scheduled publish date now needs publish permission.**
  ([#1426](https://github.com/The-Verscienta/kiln_cms/issues/1426) · [long form](docs/changelog/v0.8.0.md#a-scheduled-publish-date-now-needs-publish-permission))

- **A first-run setup wizard at `/setup` (#1317).**
  ([#1317](https://github.com/The-Verscienta/kiln_cms/issues/1317) · [long form](docs/changelog/v0.8.0.md#a-first-run-setup-wizard-at-setup-1317))

- **Official JS/TS client: `@kiln-cms/client`** (`clients/js`, #1310).
  ([#1310](https://github.com/The-Verscienta/kiln_cms/issues/1310) · [long form](docs/changelog/v0.8.0.md#official-jsts-client-kiln-cmsclient-clientsjs-1310))

- **A small public theme layer (#1318).**
  ([#1318](https://github.com/The-Verscienta/kiln_cms/issues/1318) · [long form](docs/changelog/v0.8.0.md#a-small-public-theme-layer-1318))

- **The media library is organisable**.
  ([#1316](https://github.com/The-Verscienta/kiln_cms/issues/1316) · [long form](docs/changelog/v0.8.0.md#the-media-library-is-organisable))

- **Reranking can be scoped to `/api/ask`.**
  ([#1400](https://github.com/The-Verscienta/kiln_cms/issues/1400) · [long form](docs/changelog/v0.8.0.md#reranking-can-be-scoped-to-apiask))

- **`mix kiln.search.eval` — a ranking evaluation harness.**
  ([#1398](https://github.com/The-Verscienta/kiln_cms/issues/1398) · [long form](docs/changelog/v0.8.0.md#mix-kilnsearcheval-a-ranking-evaluation-harness))

- **An any-term fallback for the keyword search leg.**
  ([#1401](https://github.com/The-Verscienta/kiln_cms/issues/1401) · [long form](docs/changelog/v0.8.0.md#an-any-term-fallback-for-the-keyword-search-leg))

- **`mix kiln.search.measure_floor` measures the semantic relevance floor on
  your corpus.**
  ([#1399](https://github.com/The-Verscienta/kiln_cms/issues/1399) · [long form](docs/changelog/v0.8.0.md#mix-kilnsearchmeasurefloor-measures-the-semantic-relevance-floor-on-your-corpus))

- **Search hits carry their score and provenance.**
  ([#1394](https://github.com/The-Verscienta/kiln_cms/issues/1394) · [long form](docs/changelog/v0.8.0.md#search-hits-carry-their-score-and-provenance))

- **A `passage` calc for grounding.**
  ([#1394](https://github.com/The-Verscienta/kiln_cms/issues/1394) · [long form](docs/changelog/v0.8.0.md#a-passage-calc-for-grounding))

- **A title leg in hybrid search: a query that names a record finds it.**
  ([#1396](https://github.com/The-Verscienta/kiln_cms/issues/1396) · [long form](docs/changelog/v0.8.0.md#a-title-leg-in-hybrid-search-a-query-that-names-a-record-finds-it))

### Changed

- **The save line says only what it knows.**
  ([#1416](https://github.com/The-Verscienta/kiln_cms/issues/1416) · [long form](docs/changelog/v0.8.0.md#the-save-line-says-only-what-it-knows))

- **Save and the workflow buttons never miss the last keystrokes.**
  ([#1416](https://github.com/The-Verscienta/kiln_cms/issues/1416) · [long form](docs/changelog/v0.8.0.md#save-and-the-workflow-buttons-never-miss-the-last-keystrokes))

- **CI's main gate is five parallel jobs instead of one serial one.**
  ([#1392](https://github.com/The-Verscienta/kiln_cms/issues/1392) · [long form](docs/changelog/v0.8.0.md#cis-main-gate-is-five-parallel-jobs-instead-of-one-serial-one))

- **The CI build cache is trusted again.**
  ([#1397](https://github.com/The-Verscienta/kiln_cms/issues/1397) · [long form](docs/changelog/v0.8.0.md#the-ci-build-cache-is-trusted-again))

### Fixed

- **Links to a section land on it.**
  ([#1439](https://github.com/The-Verscienta/kiln_cms/issues/1439) · [long form](docs/changelog/v0.8.0.md#links-to-a-section-land-on-it))

- **Clickable things show a pointer again.**
  ([#1420](https://github.com/The-Verscienta/kiln_cms/issues/1420) · [long form](docs/changelog/v0.8.0.md#clickable-things-show-a-pointer-again))

- **The per-type `semantic-search` routes keep a record the query names.**
  ([#1427](https://github.com/The-Verscienta/kiln_cms/issues/1427) · [long form](docs/changelog/v0.8.0.md#the-per-type-semantic-search-routes-keep-a-record-the-query-names))

- **A non-numeric `semantic_max_distance` now raises instead of flooring
  nothing.**
  ([#871](https://github.com/The-Verscienta/kiln_cms/issues/871) · [long form](docs/changelog/v0.8.0.md#a-non-numeric-semanticmaxdistance-now-raises-instead-of-flooring-nothing))

- **The caret stayed put through a new block's first autosave.**
  ([#1418](https://github.com/The-Verscienta/kiln_cms/issues/1418) · [long form](docs/changelog/v0.8.0.md#the-caret-stayed-put-through-a-new-blocks-first-autosave))

- **A query naming two records returned neither.**
  ([#1396](https://github.com/The-Verscienta/kiln_cms/issues/1396) · [long form](docs/changelog/v0.8.0.md#a-query-naming-two-records-returned-neither))

- **The semantic relevance floor deleted the right answers and kept the noise
  for queries that name records.**
  ([#871](https://github.com/The-Verscienta/kiln_cms/issues/871) · [long form](docs/changelog/v0.8.0.md#the-semantic-relevance-floor-deleted-the-right-answers-and-kept-the-noise-for))

- **`/api/ask` cited sources in alphabetical order of content type, not by
  relevance.**
  ([#1394](https://github.com/The-Verscienta/kiln_cms/issues/1394) · [long form](docs/changelog/v0.8.0.md#apiask-cited-sources-in-alphabetical-order-of-content-type-not-by-relevance))

- **`/api/ask` excerpts could be five words long.**
  ([#1394](https://github.com/The-Verscienta/kiln_cms/issues/1394) · [long form](docs/changelog/v0.8.0.md#apiask-excerpts-could-be-five-words-long))

- **Click a finding in the SEO or accessibility panel to be taken to it.**
  ([#1380](https://github.com/The-Verscienta/kiln_cms/issues/1380) · [long form](docs/changelog/v0.8.0.md#click-a-finding-in-the-seo-or-accessibility-panel-to-be-taken-to-it))

- **The A/V workers are tested on a file ffmpeg can actually read** (#1314's
  coverage plan).
  ([#1314](https://github.com/The-Verscienta/kiln_cms/issues/1314) · [long form](docs/changelog/v0.8.0.md#the-av-workers-are-tested-on-a-file-ffmpeg-can-actually-read-1314s-coverage-plan))

- **A long rich-text block's formatting toolbar stays in reach.**
  ([#1379](https://github.com/The-Verscienta/kiln_cms/issues/1379) · [long form](docs/changelog/v0.8.0.md#a-long-rich-text-blocks-formatting-toolbar-stays-in-reach))

- **The billing webhook's resolution ladder is tested below its top rung**
  (#1314's coverage plan).
  ([#1314](https://github.com/The-Verscienta/kiln_cms/issues/1314) · [long form](docs/changelog/v0.8.0.md#the-billing-webhooks-resolution-ladder-is-tested-below-its-top-rung-1314s))

- **Calendar burst coalescing is readable on a running deployment**.
  ([#1336](https://github.com/The-Verscienta/kiln_cms/issues/1336), [#1362](https://github.com/The-Verscienta/kiln_cms/issues/1362) · [long form](docs/changelog/v0.8.0.md#calendar-burst-coalescing-is-readable-on-a-running-deployment))

- **The System page lists the plugins compiled into this instance**.
  ([#333](https://github.com/The-Verscienta/kiln_cms/issues/333) · [long form](docs/changelog/v0.8.0.md#the-system-page-lists-the-plugins-compiled-into-this-instance))

- **The code-injection console screen is tested, and the coverage floor moves to
  82.7.**
  ([#1363](https://github.com/The-Verscienta/kiln_cms/issues/1363) · [long form](docs/changelog/v0.8.0.md#the-code-injection-console-screen-is-tested-and-the-coverage-floor-moves-to-827))

- **`mix kiln.search.check` — a CI gate for the search-vector migration every
  new content type owes**.
  ([#295](https://github.com/The-Verscienta/kiln_cms/issues/295) · [long form](docs/changelog/v0.8.0.md#mix-kilnsearchcheck-a-ci-gate-for-the-search-vector-migration-every-new-content))

- **Coverage is measured, reported and floored; the Playwright suite grows from
  14 journeys to 19**.
  ([#1314](https://github.com/The-Verscienta/kiln_cms/issues/1314) · [long form](docs/changelog/v0.8.0.md#coverage-is-measured-reported-and-floored-the-playwright-suite-grows-from-14))

- **A canonical deploy guide, `docs/deploy.md`**.
  ([#1312](https://github.com/The-Verscienta/kiln_cms/issues/1312) · [long form](docs/changelog/v0.8.0.md#a-canonical-deploy-guide-docsdeploymd))

- **`KilnCMS.Search.Meilisearch.reindex_all/0`** — the full Meilisearch backfill
  as a release-callable function (`bin/kiln_cms rpc
  'KilnCMS.Search.Meilisearch.reindex_all()'`), so a production release, which
  has no Mix, can do what `mix kiln.meili.reindex` does from a checkout; the Mix
  task now wraps it.
  ([long form](docs/changelog/v0.8.0.md#kilncmssearchmeilisearchreindexall0-the-full-meilisearch-backfill-as-a-release))

- **The form mail workers and the Bluesky provider are actually exercised, and
  `docs/test-coverage-plan.md` says what is next.**
  ([#1339](https://github.com/The-Verscienta/kiln_cms/issues/1339) · [long form](docs/changelog/v0.8.0.md#the-form-mail-workers-and-the-bluesky-provider-are-actually-exercised-and))

- **A keystroke that raced "Add block" no longer deletes the block — or crashes
  the editor**.
  ([#1334](https://github.com/The-Verscienta/kiln_cms/issues/1334) · [long form](docs/changelog/v0.8.0.md#a-keystroke-that-raced-add-block-no-longer-deletes-the-block-or-crashes-the))

- **The rich-text toolbar didn't show Bold (or any mark) as pressed until you
  typed.**
  ([#1381](https://github.com/The-Verscienta/kiln_cms/issues/1381) · [long form](docs/changelog/v0.8.0.md#the-rich-text-toolbar-didnt-show-bold-or-any-mark-as-pressed-until-you-typed))

- **Dragging a chip on the editorial calendar did nothing**.
  ([#1314](https://github.com/The-Verscienta/kiln_cms/issues/1314) · [long form](docs/changelog/v0.8.0.md#dragging-a-chip-on-the-editorial-calendar-did-nothing))

- **The three roadmap documents no longer contradict the issue tracker** (#1313,
  partial).
  ([#1313](https://github.com/The-Verscienta/kiln_cms/issues/1313), [#42](https://github.com/The-Verscienta/kiln_cms/issues/42), [#48](https://github.com/The-Verscienta/kiln_cms/issues/48), [#57](https://github.com/The-Verscienta/kiln_cms/issues/57), [#60](https://github.com/The-Verscienta/kiln_cms/issues/60), [#51](https://github.com/The-Verscienta/kiln_cms/issues/51), [#56](https://github.com/The-Verscienta/kiln_cms/issues/56), [#331](https://github.com/The-Verscienta/kiln_cms/issues/331), [#332](https://github.com/The-Verscienta/kiln_cms/issues/332), [#336](https://github.com/The-Verscienta/kiln_cms/issues/336), [#337](https://github.com/The-Verscienta/kiln_cms/issues/337), [#339](https://github.com/The-Verscienta/kiln_cms/issues/339), [#356](https://github.com/The-Verscienta/kiln_cms/issues/356), [#333](https://github.com/The-Verscienta/kiln_cms/issues/333), [#334](https://github.com/The-Verscienta/kiln_cms/issues/334), [#1324](https://github.com/The-Verscienta/kiln_cms/issues/1324), [#623](https://github.com/The-Verscienta/kiln_cms/issues/623) · [long form](docs/changelog/v0.8.0.md#the-three-roadmap-documents-no-longer-contradict-the-issue-tracker-1313-partial))

- **A content release that aborts is no longer silent**.
  ([#500](https://github.com/The-Verscienta/kiln_cms/issues/500) · [long form](docs/changelog/v0.8.0.md#a-content-release-that-aborts-is-no-longer-silent))

- **A release's `transaction_timeout_ms` now bounds what it claimed to bound**.
  ([#500](https://github.com/The-Verscienta/kiln_cms/issues/500) · [long form](docs/changelog/v0.8.0.md#a-releases-transactiontimeoutms-now-bounds-what-it-claimed-to-bound))

- **The release console totals its readiness verdicts and withholds a go-live
  that could only abort**.
  ([#500](https://github.com/The-Verscienta/kiln_cms/issues/500) · [long form](docs/changelog/v0.8.0.md#the-release-console-totals-its-readiness-verdicts-and-withholds-a-go-live-that))

- **A release item's publish/unpublish choice can be corrected in place**.
  ([#500](https://github.com/The-Verscienta/kiln_cms/issues/500) · [long form](docs/changelog/v0.8.0.md#a-release-items-publishunpublish-choice-can-be-corrected-in-place))

- **A `custom_fields` key with no `FieldDefinition` is refused instead of
  vanishing out of a successful write** (#295 family).
  ([#295](https://github.com/The-Verscienta/kiln_cms/issues/295) · [long form](docs/changelog/v0.8.0.md#a-customfields-key-with-no-fielddefinition-is-refused-instead-of-vanishing-out))

- **Renaming a `FieldDefinition` now moves its stored values, and destroying one
  purges them at once instead of leaving them to be destroyed by an unrelated
  later edit** (#710 follow-up).
  ([#710](https://github.com/The-Verscienta/kiln_cms/issues/710), [#329](https://github.com/The-Verscienta/kiln_cms/issues/329) · [long form](docs/changelog/v0.8.0.md#renaming-a-fielddefinition-now-moves-its-stored-values-and-destroying-one))

- **One content type missing its `search_vector` migration no longer 500s the
  whole site's search**.
  ([#295](https://github.com/The-Verscienta/kiln_cms/issues/295) · [long form](docs/changelog/v0.8.0.md#one-content-type-missing-its-searchvector-migration-no-longer-500s-the-whole))

- **The plugin catalog now counts advisories and spam checks too**.
  ([#333](https://github.com/The-Verscienta/kiln_cms/issues/333) · [long form](docs/changelog/v0.8.0.md#the-plugin-catalog-now-counts-advisories-and-spam-checks-too))

- **`mix kiln.plugins.list` now counts every route kind a plugin contributes**.
  ([#333](https://github.com/The-Verscienta/kiln_cms/issues/333) · [long form](docs/changelog/v0.8.0.md#mix-kilnpluginslist-now-counts-every-route-kind-a-plugin-contributes))

- **A media drawer opened straight after an upload now picks up the dimensions
  the variant worker writes**.
  ([#1314](https://github.com/The-Verscienta/kiln_cms/issues/1314) · [long form](docs/changelog/v0.8.0.md#a-media-drawer-opened-straight-after-an-upload-now-picks-up-the-dimensions-the))

- **A collab room closed by periodic re-authorization now recovers when the
  grant comes back.**
  ([#775](https://github.com/The-Verscienta/kiln_cms/issues/775) · [long form](docs/changelog/v0.8.0.md#a-collab-room-closed-by-periodic-re-authorization-now-recovers-when-the-grant))

- **Calendar reschedule: padding days, same-day drops, and hand-pushed lanes.**
  ([#1332](https://github.com/The-Verscienta/kiln_cms/issues/1332) · [long form](docs/changelog/v0.8.0.md#calendar-reschedule-padding-days-same-day-drops-and-hand-pushed-lanes))

### Security

- **`/ws/gql`, `/ws/bridge` and `/ws/collab` connects are now budgeted per
  client address**, closing the `/ws/*` half of `docs/threat-model.md` item 10's
  residual gap (the `/live` half was closed earlier by #1183).
  ([#1183](https://github.com/The-Verscienta/kiln_cms/issues/1183), [#1305](https://github.com/The-Verscienta/kiln_cms/issues/1305) · [long form](docs/changelog/v0.8.0.md#wsgql-wsbridge-and-wscollab-connects-are-now-budgeted-per-client-address))

- **Every policy bypass on a request path now says why it is safe, and a gate
  keeps it that way**.
  ([#1309](https://github.com/The-Verscienta/kiln_cms/issues/1309), [#1402](https://github.com/The-Verscienta/kiln_cms/issues/1402) · [long form](docs/decisions/0001-policy-bypasses-on-request-paths-must-name-their-reason-and-a-gate-enforces-it.md))

- **Frames on an established `/ws/collab` connection are budgeted per account**.
  ([#1305](https://github.com/The-Verscienta/kiln_cms/issues/1305), [#1183](https://github.com/The-Verscienta/kiln_cms/issues/1183) · [long form](docs/decisions/0002-socket-budgets-are-keyed-on-the-actor-not-the-address-or-the-connection.md))

### Removed

- **A dead `blank_to_nil/1` in `KilnCMSWeb.CodeInjectionLive`.**
  ([#1363](https://github.com/The-Verscienta/kiln_cms/issues/1363) · [long form](docs/changelog/v0.8.0.md#a-dead-blanktonil1-in-kilncmswebcodeinjectionlive))

## [0.7.0] - 2026-08-16

Long form: [docs/changelog/v0.7.0.md](docs/changelog/v0.7.0.md) —
the 0.7.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Added

- **Content lifecycles: expiry actions and a freshness axis.**
  ([long form](docs/changelog/v0.7.0.md#content-lifecycles-expiry-actions-and-a-freshness-axis))

- **An unresolved-discussion filter over the block tree.**
  ([long form](docs/changelog/v0.7.0.md#an-unresolved-discussion-filter-over-the-block-tree))

- **A block's discussion can become accountable work.**
  ([long form](docs/changelog/v0.7.0.md#a-blocks-discussion-can-become-accountable-work))

- **Inline block discussions in the content editor** — the surface half.
  ([long form](docs/changelog/v0.7.0.md#inline-block-discussions-in-the-content-editor-the-surface-half))

- **Block-anchored editorial tasks** — the model half of inline block
  discussions.
  ([long form](docs/changelog/v0.7.0.md#block-anchored-editorial-tasks-the-model-half-of-inline-block-discussions))

- **The editorial calendar grew week and list views, filters, and live
  updates.**
  ([long form](docs/changelog/v0.7.0.md#the-editorial-calendar-grew-week-and-list-views-filters-and-live-updates))

- **The editorial calendar became a control surface: drag-to-reschedule and Mark
  reviewed.**
  ([long form](docs/changelog/v0.7.0.md#the-editorial-calendar-became-a-control-surface-drag-to-reschedule-and-mark))

- **Stale content raises real work: a freshness sweep, two automation triggers,
  and a `create_task` reaction.**
  ([#501](https://github.com/The-Verscienta/kiln_cms/issues/501) · [long form](docs/changelog/v0.7.0.md#stale-content-raises-real-work-a-freshness-sweep-two-automation-triggers-and-a))

- **Office documents and zip archives in the document library**.
  ([#808](https://github.com/The-Verscienta/kiln_cms/issues/808), [#481](https://github.com/The-Verscienta/kiln_cms/issues/481) · [long form](docs/changelog/v0.7.0.md#office-documents-and-zip-archives-in-the-document-library))

- **`EMBED_ORIGINS_LOCKED` — an operator ceiling over what a tenant may open to
  framing**.
  ([#1133](https://github.com/The-Verscienta/kiln_cms/issues/1133), [#648](https://github.com/The-Verscienta/kiln_cms/issues/648), [#1131](https://github.com/The-Verscienta/kiln_cms/issues/1131) · [long form](docs/changelog/v0.7.0.md#embedoriginslocked-an-operator-ceiling-over-what-a-tenant-may-open-to-framing))

- **XLIFF export now carries `legacy_html` prose**.
  ([#1106](https://github.com/The-Verscienta/kiln_cms/issues/1106) · [long form](docs/changelog/v0.7.0.md#xliff-export-now-carries-legacyhtml-prose))

- **The A/V metadata strip can be deferred to a worker, behind a quarantine**.
  ([#1122](https://github.com/The-Verscienta/kiln_cms/issues/1122), [#1112](https://github.com/The-Verscienta/kiln_cms/issues/1112) · [long form](docs/changelog/v0.7.0.md#the-av-metadata-strip-can-be-deferred-to-a-worker-behind-a-quarantine))

### Changed

- **`suggest_tags/2` persists tag-name vectors and ranks in one pgvector
  query**.
  ([#1085](https://github.com/The-Verscienta/kiln_cms/issues/1085), [#851](https://github.com/The-Verscienta/kiln_cms/issues/851), [#1076](https://github.com/The-Verscienta/kiln_cms/issues/1076), [#998](https://github.com/The-Verscienta/kiln_cms/issues/998) · [long form](docs/changelog/v0.7.0.md#suggesttags2-persists-tag-name-vectors-and-ranks-in-one-pgvector-query))

- **`PendingSignIn.mint/4` is now `mint_and_hold/4`, and refuses the caller's
  own credential**.
  ([#1171](https://github.com/The-Verscienta/kiln_cms/issues/1171), [#1170](https://github.com/The-Verscienta/kiln_cms/issues/1170), [#742](https://github.com/The-Verscienta/kiln_cms/issues/742) · [long form](docs/changelog/v0.7.0.md#pendingsigninmint4-is-now-mintandhold4-and-refuses-the-callers-own-credential))

- **One shape for the nine per-org settings resources, and one resolver for
  their cached reads**.
  ([#1080](https://github.com/The-Verscienta/kiln_cms/issues/1080), [#1077](https://github.com/The-Verscienta/kiln_cms/issues/1077) · [long form](docs/changelog/v0.7.0.md#one-shape-for-the-nine-per-org-settings-resources-and-one-resolver-for-their))

### Security

- **The editor console can be served from a host no tenant controls** (#740,
  steps 1–2 of the investigation on that issue).
  ([#740](https://github.com/The-Verscienta/kiln_cms/issues/740), [#490](https://github.com/The-Verscienta/kiln_cms/issues/490) · [long form](docs/changelog/v0.7.0.md#the-editor-console-can-be-served-from-a-host-no-tenant-controls-740-steps-12-of))

- **Content experiments: the editor UI** (#982, #499 phase 2; closes #1087).
  ([#982](https://github.com/The-Verscienta/kiln_cms/issues/982), [#499](https://github.com/The-Verscienta/kiln_cms/issues/499), [#1087](https://github.com/The-Verscienta/kiln_cms/issues/1087) · [long form](docs/changelog/v0.7.0.md#content-experiments-the-editor-ui-982-499-phase-2-closes-1087))

- **The two-factor hold's dependency on AshAuthentication is now pinned in both
  directions**.
  ([#1172](https://github.com/The-Verscienta/kiln_cms/issues/1172), [#742](https://github.com/The-Verscienta/kiln_cms/issues/742) · [long form](docs/changelog/v0.7.0.md#the-two-factor-holds-dependency-on-ashauthentication-is-now-pinned-in-both))

- **`/editor/forms/settings` — a production-reachable page for the per-site form
  settings**.
  ([#1232](https://github.com/The-Verscienta/kiln_cms/issues/1232), [#1131](https://github.com/The-Verscienta/kiln_cms/issues/1131), [#477](https://github.com/The-Verscienta/kiln_cms/issues/477) · [long form](docs/changelog/v0.7.0.md#editorformssettings-a-production-reachable-page-for-the-per-site-form-settings))

- **ActivityPub federation, phase 2: the admin page, blocks, and a replay nonce
  store**.
  ([#967](https://github.com/The-Verscienta/kiln_cms/issues/967), [#743](https://github.com/The-Verscienta/kiln_cms/issues/743) · [long form](docs/changelog/v0.7.0.md#activitypub-federation-phase-2-the-admin-page-blocks-and-a-replay-nonce-store))

- **`/live` root joins are budgeted per client address**.
  ([#1183](https://github.com/The-Verscienta/kiln_cms/issues/1183), [#678](https://github.com/The-Verscienta/kiln_cms/issues/678) · [long form](docs/changelog/v0.7.0.md#live-root-joins-are-budgeted-per-client-address))

## [0.6.0] - 2026-08-12

Long form: [docs/changelog/v0.6.0.md](docs/changelog/v0.6.0.md) —
the 0.6.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Added

- **A per-org default for the form embed allowlist**.
  ([#1131](https://github.com/The-Verscienta/kiln_cms/issues/1131), [#648](https://github.com/The-Verscienta/kiln_cms/issues/648), [#1130](https://github.com/The-Verscienta/kiln_cms/issues/1130) · [long form](docs/changelog/v0.6.0.md#a-per-org-default-for-the-form-embed-allowlist))

- **Boot warns when the chain cannot detect splices**.
  ([#1056](https://github.com/The-Verscienta/kiln_cms/issues/1056) · [long form](docs/changelog/v0.6.0.md#boot-warns-when-the-chain-cannot-detect-splices))

- **Claim checking is per site, and has a page**.
  ([#857](https://github.com/The-Verscienta/kiln_cms/issues/857) · [long form](docs/changelog/v0.6.0.md#claim-checking-is-per-site-and-has-a-page))

- **The governance dashboard answers "what are we claiming right now"**.
  ([#858](https://github.com/The-Verscienta/kiln_cms/issues/858), [#377](https://github.com/The-Verscienta/kiln_cms/issues/377), [#352](https://github.com/The-Verscienta/kiln_cms/issues/352), [#857](https://github.com/The-Verscienta/kiln_cms/issues/857) · [long form](docs/changelog/v0.6.0.md#the-governance-dashboard-answers-what-are-we-claiming-right-now))

- **Unsplash search in the content editor's image picker.**
  ([long form](docs/changelog/v0.6.0.md#unsplash-search-in-the-content-editors-image-picker))

### Fixed

- **The xmerl name-budget scanner no longer trips OTP 29's dialyzer** (#599
  family).
  ([#599](https://github.com/The-Verscienta/kiln_cms/issues/599) · [long form](docs/changelog/v0.6.0.md#the-xmerl-name-budget-scanner-no-longer-trips-otp-29s-dialyzer-599-family))

- **A database outage no longer 404s every request as an unknown host**.
  ([#341](https://github.com/The-Verscienta/kiln_cms/issues/341), [#1124](https://github.com/The-Verscienta/kiln_cms/issues/1124), [#563](https://github.com/The-Verscienta/kiln_cms/issues/563) · [long form](docs/changelog/v0.6.0.md#a-database-outage-no-longer-404s-every-request-as-an-unknown-host))

- **The admin delivery-cache purge reaches every node**.
  ([#1138](https://github.com/The-Verscienta/kiln_cms/issues/1138) · [long form](docs/changelog/v0.6.0.md#the-admin-delivery-cache-purge-reaches-every-node))

- **A delivery page's ETag now moves when `<head>` settings change**.
  ([#1079](https://github.com/The-Verscienta/kiln_cms/issues/1079) · [long form](docs/changelog/v0.6.0.md#a-delivery-pages-etag-now-moves-when-head-settings-change))

- **Visual editing opens the locale variant you clicked**.
  ([#1104](https://github.com/The-Verscienta/kiln_cms/issues/1104), [#502](https://github.com/The-Verscienta/kiln_cms/issues/502) · [long form](docs/changelog/v0.6.0.md#visual-editing-opens-the-locale-variant-you-clicked))

- **Presentation preview iframe is sandboxed when it shares the console's
  origin**.
  ([#1059](https://github.com/The-Verscienta/kiln_cms/issues/1059) · [long form](docs/changelog/v0.6.0.md#presentation-preview-iframe-is-sandboxed-when-it-shares-the-consoles-origin))

- **A dead app-icon URL no longer keeps `apple-touch-icon` pointed at a 404**.
  ([#1147](https://github.com/The-Verscienta/kiln_cms/issues/1147) · [long form](docs/changelog/v0.6.0.md#a-dead-app-icon-url-no-longer-keeps-apple-touch-icon-pointed-at-a-404))

- **`CollabPersisterTest`'s negative assertion now anchors on a confirmed prior
  write instead of an unwritten seed value**.
  ([#1095](https://github.com/The-Verscienta/kiln_cms/issues/1095), [#1067](https://github.com/The-Verscienta/kiln_cms/issues/1067) · [long form](docs/changelog/v0.6.0.md#collabpersistertests-negative-assertion-now-anchors-on-a-confirmed-prior-write))

- **Four tests' copies of the experiments config fixture now bust the cache on
  restore, like the one that already did**.
  ([#1120](https://github.com/The-Verscienta/kiln_cms/issues/1120), [#1110](https://github.com/The-Verscienta/kiln_cms/issues/1110), [#1210](https://github.com/The-Verscienta/kiln_cms/issues/1210) · [long form](docs/changelog/v0.6.0.md#four-tests-copies-of-the-experiments-config-fixture-now-bust-the-cache-on))

- **The content editor no longer loads every tag in the org on mount**.
  ([#1149](https://github.com/The-Verscienta/kiln_cms/issues/1149), [#638](https://github.com/The-Verscienta/kiln_cms/issues/638) · [long form](docs/changelog/v0.6.0.md#the-content-editor-no-longer-loads-every-tag-in-the-org-on-mount))

- **A losing workflow-transition race now returns a 409, not an opaque 400 plus
  a spammed stacktrace**.
  ([#923](https://github.com/The-Verscienta/kiln_cms/issues/923), [#879](https://github.com/The-Verscienta/kiln_cms/issues/879), [#880](https://github.com/The-Verscienta/kiln_cms/issues/880), [#914](https://github.com/The-Verscienta/kiln_cms/issues/914) · [long form](docs/changelog/v0.6.0.md#a-losing-workflow-transition-race-now-returns-a-409-not-an-opaque-400-plus-a))

- **A missing responsive-label image encoder (no AVIF build, a `thumb.avif` past
  a dimension ceiling) re-decoded the source on every regeneration run,
  forever**.
  ([#1036](https://github.com/The-Verscienta/kiln_cms/issues/1036), [#1000](https://github.com/The-Verscienta/kiln_cms/issues/1000) · [long form](docs/changelog/v0.6.0.md#a-missing-responsive-label-image-encoder-no-avif-build-a-thumbavif-past-a))

- **Archiving a published document now tells subscribers it left delivery**.
  ([#914](https://github.com/The-Verscienta/kiln_cms/issues/914), [#879](https://github.com/The-Verscienta/kiln_cms/issues/879), [#1026](https://github.com/The-Verscienta/kiln_cms/issues/1026) · [long form](docs/changelog/v0.6.0.md#archiving-a-published-document-now-tells-subscribers-it-left-delivery))

- **Publishing no longer discards prose a collab room was still holding**.
  ([#1061](https://github.com/The-Verscienta/kiln_cms/issues/1061) · [long form](docs/changelog/v0.6.0.md#publishing-no-longer-discards-prose-a-collab-room-was-still-holding))

- **The in-context and Presentation editors no longer accept edits they cannot
  save**.
  ([#1159](https://github.com/The-Verscienta/kiln_cms/issues/1159), [#550](https://github.com/The-Verscienta/kiln_cms/issues/550) · [long form](docs/changelog/v0.6.0.md#the-in-context-and-presentation-editors-no-longer-accept-edits-they-cannot-save))

- **Six console actions that authorize nothing now re-check who is asking**.
  ([#1166](https://github.com/The-Verscienta/kiln_cms/issues/1166) · [long form](docs/changelog/v0.6.0.md#six-console-actions-that-authorize-nothing-now-re-check-who-is-asking))

- **A one-click translation honours the acting editor's field grants**.
  ([#1157](https://github.com/The-Verscienta/kiln_cms/issues/1157), [#929](https://github.com/The-Verscienta/kiln_cms/issues/929) · [long form](docs/changelog/v0.6.0.md#a-one-click-translation-honours-the-acting-editors-field-grants))

- **The block envelope is no longer mistaken for a restricted field**, which was
  silently costing every non-admin translation its block ids.
  ([#502](https://github.com/The-Verscienta/kiln_cms/issues/502) · [long form](docs/changelog/v0.6.0.md#the-block-envelope-is-no-longer-mistaken-for-a-restricted-field-which-was))

- **Taking a backup now needs a platform admin, and is re-checked when the
  button is pressed**.
  ([#1160](https://github.com/The-Verscienta/kiln_cms/issues/1160) · [long form](docs/changelog/v0.6.0.md#taking-a-backup-now-needs-a-platform-admin-and-is-re-checked-when-the-button-is))

- **404 capture no longer evicts real misses before attacker junk**.
  ([#920](https://github.com/The-Verscienta/kiln_cms/issues/920) · [long form](docs/changelog/v0.6.0.md#404-capture-no-longer-evicts-real-misses-before-attacker-junk))

- **The ActivityPub inbox no longer fetches an actor it has no use for**.
  ([#966](https://github.com/The-Verscienta/kiln_cms/issues/966) · [long form](docs/changelog/v0.6.0.md#the-activitypub-inbox-no-longer-fetches-an-actor-it-has-no-use-for))

- The content editor no longer offers **Duplicate** or **Create translation** to
  an actor who may open a record without being able to write it.
  ([#922](https://github.com/The-Verscienta/kiln_cms/issues/922) · [long form](docs/changelog/v0.6.0.md#the-content-editor-no-longer-offers-duplicate-or-create-translation-to-an-actor))

### Security

- **The three prompt builders' data fence now carries a per-call nonce instead
  of a static, publicly-known delimiter**.
  ([#1065](https://github.com/The-Verscienta/kiln_cms/issues/1065), [#945](https://github.com/The-Verscienta/kiln_cms/issues/945) · [long form](docs/decisions/0007-the-prompt-data-fence-uses-a-per-call-nonce-not-a-static-delimiter.md))

- **A reusable fragment's content is no longer invisible to search, word count,
  and the editor's own preview**.
  ([#910](https://github.com/The-Verscienta/kiln_cms/issues/910), [#479](https://github.com/The-Verscienta/kiln_cms/issues/479), [#1190](https://github.com/The-Verscienta/kiln_cms/issues/1190), [#1191](https://github.com/The-Verscienta/kiln_cms/issues/1191), [#1192](https://github.com/The-Verscienta/kiln_cms/issues/1192) · [long form](docs/changelog/v0.6.0.md#a-reusable-fragments-content-is-no-longer-invisible-to-search-word-count-and))

- **The governance checkpoint chain's link digest now covers `covered_at` and
  `key_id`, closing a gap `link_failures/1` could not see**.
  ([#892](https://github.com/The-Verscienta/kiln_cms/issues/892), [#732](https://github.com/The-Verscienta/kiln_cms/issues/732) · [long form](docs/changelog/v0.6.0.md#the-governance-checkpoint-chains-link-digest-now-covers-coveredat-and-keyid))

- **A flood of unresolvable hosts against the LiveView and socket transports now
  reaches an operator, not just the plug**.
  ([#678](https://github.com/The-Verscienta/kiln_cms/issues/678), [#659](https://github.com/The-Verscienta/kiln_cms/issues/659), [#677](https://github.com/The-Verscienta/kiln_cms/issues/677), [#1183](https://github.com/The-Verscienta/kiln_cms/issues/1183) · [long form](docs/changelog/v0.6.0.md#a-flood-of-unresolvable-hosts-against-the-liveview-and-socket-transports-now))

- **The analytics export is now shown, not asserted, to resist arithmetic
  recovery of a suppressed referrer count**.
  ([#777](https://github.com/The-Verscienta/kiln_cms/issues/777), [#620](https://github.com/The-Verscienta/kiln_cms/issues/620), [#1054](https://github.com/The-Verscienta/kiln_cms/issues/1054), [#1073](https://github.com/The-Verscienta/kiln_cms/issues/1073) · [long form](docs/changelog/v0.6.0.md#the-analytics-export-is-now-shown-not-asserted-to-resist-arithmetic-recovery-of))

- **An abandoned two-factor sign-in no longer leaves a usable token behind**.
  ([#742](https://github.com/The-Verscienta/kiln_cms/issues/742), [#726](https://github.com/The-Verscienta/kiln_cms/issues/726), [#761](https://github.com/The-Verscienta/kiln_cms/issues/761) · [long form](docs/changelog/v0.6.0.md#an-abandoned-two-factor-sign-in-no-longer-leaves-a-usable-token-behind))

## [0.5.0] - 2026-08-09

Long form: [docs/changelog/v0.5.0.md](docs/changelog/v0.5.0.md) —
the 0.5.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

### Upgrade notes

- **The occurrence backfill runs itself** (#766) — no step to perform, but worth
  knowing it happens.
  ([#766](https://github.com/The-Verscienta/kiln_cms/issues/766) · [long form](docs/changelog/v0.5.0.md#the-occurrence-backfill-runs-itself-766-no-step-to-perform-but-worth-knowing-it))

- **Rolling back past the history-anchor sequence migration is a one-way door
  for the audit surface.**
  ([#666](https://github.com/The-Verscienta/kiln_cms/issues/666) · [long form](docs/changelog/v0.5.0.md#rolling-back-past-the-history-anchor-sequence-migration-is-a-one-way-door-for))

- **It will not stop your deployment coming up.**
  ([#597](https://github.com/The-Verscienta/kiln_cms/issues/597) · [long form](docs/changelog/v0.5.0.md#it-will-not-stop-your-deployment-coming-up))

- **Rolling the release back is not symmetric.**
  ([long form](docs/changelog/v0.5.0.md#rolling-the-release-back-is-not-symmetric))

- **Integer-valued variables are now bounded at 2³¹-1** (#1091), which affects
  `BACKUP_KEEP_DAYS`, `BACKUP_STALE_AFTER_HOURS`, `KILN_READING_TIME_WPM`,
  `KILN_EXPERIMENTS_STICKY_DAYS` and `KILN_ANALYTICS_LOW_COUNT_THRESHOLD`.
  ([#1091](https://github.com/The-Verscienta/kiln_cms/issues/1091) · [long form](docs/changelog/v0.5.0.md#integer-valued-variables-are-now-bounded-at-2³¹-1-1091-which-affects))

### Breaking

- **`POST /api/auth/sign_in` can now answer `200` instead of `201`, and any
  client that branches on the presence of `token` will read that as a failure.**
  ([#726](https://github.com/The-Verscienta/kiln_cms/issues/726) · [long form](docs/changelog/v0.5.0.md#post-apiauthsignin-can-now-answer-200-instead-of-201-and-any-client-that))

- **Everyone is signed out once on deploy.**
  ([#686](https://github.com/The-Verscienta/kiln_cms/issues/686) · [long form](docs/changelog/v0.5.0.md#everyone-is-signed-out-once-on-deploy))

- **Set `EMBED_ORIGINS` before deploying if you embed forms on other sites.**
  ([#562](https://github.com/The-Verscienta/kiln_cms/issues/562), [#648](https://github.com/The-Verscienta/kiln_cms/issues/648) · [long form](docs/changelog/v0.5.0.md#set-embedorigins-before-deploying-if-you-embed-forms-on-other-sites))

- **Overlays that call `KilnCMSWeb.Tenant.current_org_id/1` or `current_org/1`
  outside a request now raise.**
  ([#563](https://github.com/The-Verscienta/kiln_cms/issues/563) · [long form](docs/changelog/v0.5.0.md#overlays-that-call-kilncmswebtenantcurrentorgid1-or-currentorg1-outside-a))

- **Check `DATABASE_SSL` before deploying, if you set it at all.**
  ([#606](https://github.com/The-Verscienta/kiln_cms/issues/606) · [long form](docs/changelog/v0.5.0.md#check-databasessl-before-deploying-if-you-set-it-at-all))

- **Check `PHX_SERVER` too, if you set it to something false-looking.**
  ([long form](docs/changelog/v0.5.0.md#check-phxserver-too-if-you-set-it-to-something-false-looking))

### Added

- **A white-labelled site installs under its own icon, and its offline page
  carries its own name**.
  ([#629](https://github.com/The-Verscienta/kiln_cms/issues/629) · [long form](docs/changelog/v0.5.0.md#a-white-labelled-site-installs-under-its-own-icon-and-its-offline-page-carries))

- **The governance dashboard says whether history is actually being witnessed**.
  ([#731](https://github.com/The-Verscienta/kiln_cms/issues/731) · [long form](docs/changelog/v0.5.0.md#the-governance-dashboard-says-whether-history-is-actually-being-witnessed))

- **XLIFF 2.0 export/import for translation vendors**.
  ([#502](https://github.com/The-Verscienta/kiln_cms/issues/502), [#865](https://github.com/The-Verscienta/kiln_cms/issues/865), [#954](https://github.com/The-Verscienta/kiln_cms/issues/954) · [long form](docs/changelog/v0.5.0.md#xliff-20-exportimport-for-translation-vendors))

- **Events: "what's on, soonest first"**.
  ([#766](https://github.com/The-Verscienta/kiln_cms/issues/766), [#480](https://github.com/The-Verscienta/kiln_cms/issues/480) · [long form](docs/decisions/0009-events-are-a-shape-content-can-take-not-a-resource-of-their-own.md))

- **Feed syndication is a per-site setting**.
  ([#719](https://github.com/The-Verscienta/kiln_cms/issues/719) · [long form](docs/changelog/v0.5.0.md#feed-syndication-is-a-per-site-setting))

- **Content experiments — A/B testing published content** (#499, phase 1).
  ([#499](https://github.com/The-Verscienta/kiln_cms/issues/499) · [long form](docs/changelog/v0.5.0.md#content-experiments-ab-testing-published-content-499-phase-1))

- **ActivityPub federation: a Kiln site as a fediverse actor** (#491, phase 1).
  ([#491](https://github.com/The-Verscienta/kiln_cms/issues/491) · [long form](docs/changelog/v0.5.0.md#activitypub-federation-a-kiln-site-as-a-fediverse-actor-491-phase-1))

- **Reusable content fragments.**
  ([#479](https://github.com/The-Verscienta/kiln_cms/issues/479) · [long form](docs/changelog/v0.5.0.md#reusable-content-fragments))

- **JSON Schema / TypeScript export of block definitions.**
  ([#430](https://github.com/The-Verscienta/kiln_cms/issues/430) · [long form](docs/changelog/v0.5.0.md#json-schema-typescript-export-of-block-definitions))

- **Bulk content import/export, and a WordPress (WXR) importer.**
  ([#487](https://github.com/The-Verscienta/kiln_cms/issues/487), [#472](https://github.com/The-Verscienta/kiln_cms/issues/472) · [long form](docs/changelog/v0.5.0.md#bulk-content-importexport-and-a-wordpress-wxr-importer))

- **`KilnCMS.Blocks.Html`** reads legacy HTML back into Portable Text and typed
  blocks — the direction `Blocks.PortableText` did not go.
  ([#940](https://github.com/The-Verscienta/kiln_cms/issues/940) · [long form](docs/changelog/v0.5.0.md#kilncmsblockshtml-reads-legacy-html-back-into-portable-text-and-typed-blocks))

### Changed

- **A translation now keeps the source's block ids**.
  ([#502](https://github.com/The-Verscienta/kiln_cms/issues/502) · [long form](docs/changelog/v0.5.0.md#a-translation-now-keeps-the-sources-block-ids))

- **The media ingest pipeline is one module.**
  ([#940](https://github.com/The-Verscienta/kiln_cms/issues/940) · [long form](docs/changelog/v0.5.0.md#the-media-ingest-pipeline-is-one-module))

- **WebP/AVIF variants, quality settings, and bulk regeneration.**
  ([#473](https://github.com/The-Verscienta/kiln_cms/issues/473) · [long form](docs/changelog/v0.5.0.md#webpavif-variants-quality-settings-and-bulk-regeneration))

- **Editor-managed navigation menus.**
  ([#466](https://github.com/The-Verscienta/kiln_cms/issues/466) · [long form](docs/changelog/v0.5.0.md#editor-managed-navigation-menus))

### Fixed

- **A field-granted editor is no longer offered a billed AI run the save will
  refuse**.
  ([#868](https://github.com/The-Verscienta/kiln_cms/issues/868) · [long form](docs/changelog/v0.5.0.md#a-field-granted-editor-is-no-longer-offered-a-billed-ai-run-the-save-will-refuse))

- **The editor's tag picker no longer detaches tags it never showed you**.
  ([#638](https://github.com/The-Verscienta/kiln_cms/issues/638), [#636](https://github.com/The-Verscienta/kiln_cms/issues/636) · [long form](docs/changelog/v0.5.0.md#the-editors-tag-picker-no-longer-detaches-tags-it-never-showed-you))

- **A navigation subtree that goes missing can be got back**.
  ([#900](https://github.com/The-Verscienta/kiln_cms/issues/900) · [long form](docs/changelog/v0.5.0.md#a-navigation-subtree-that-goes-missing-can-be-got-back))

- **Changing a nested heading's level in a Columns block now takes effect**.
  ([#893](https://github.com/The-Verscienta/kiln_cms/issues/893) · [long form](docs/changelog/v0.5.0.md#changing-a-nested-headings-level-in-a-columns-block-now-takes-effect))

- **The collab-editor flake is checked for, not just fixed**.
  ([#1067](https://github.com/The-Verscienta/kiln_cms/issues/1067), [#1090](https://github.com/The-Verscienta/kiln_cms/issues/1090) · [long form](docs/changelog/v0.5.0.md#the-collab-editor-flake-is-checked-for-not-just-fixed))

- **Referrer suppression now actually suppresses**.
  ([#1073](https://github.com/The-Verscienta/kiln_cms/issues/1073), [#620](https://github.com/The-Verscienta/kiln_cms/issues/620), [#777](https://github.com/The-Verscienta/kiln_cms/issues/777) · [long form](docs/changelog/v0.5.0.md#referrer-suppression-now-actually-suppresses))

- **Turning off full-content feeds now empties the cached feed bodies on every
  node**.
  ([#1078](https://github.com/The-Verscienta/kiln_cms/issues/1078), [#719](https://github.com/The-Verscienta/kiln_cms/issues/719) · [long form](docs/changelog/v0.5.0.md#turning-off-full-content-feeds-now-empties-the-cached-feed-bodies-on-every-node))

- **The tag-suggestion threshold is measured now, and the old one was inert**.
  ([#1086](https://github.com/The-Verscienta/kiln_cms/issues/1086), [#851](https://github.com/The-Verscienta/kiln_cms/issues/851) · [long form](docs/changelog/v0.5.0.md#the-tag-suggestion-threshold-is-measured-now-and-the-old-one-was-inert))

- **A content type's default SEO description now reaches every surface that
  renders one**.
  ([#1102](https://github.com/The-Verscienta/kiln_cms/issues/1102), [#805](https://github.com/The-Verscienta/kiln_cms/issues/805) · [long form](docs/changelog/v0.5.0.md#a-content-types-default-seo-description-now-reaches-every-surface-that-renders))

- **The form builder showed `%{value}` instead of the value it was refusing.**
  ([#1130](https://github.com/The-Verscienta/kiln_cms/issues/1130) · [long form](docs/changelog/v0.5.0.md#the-form-builder-showed-value-instead-of-the-value-it-was-refusing))

- **The embed page now sends `Vary: Accept-Language`.**
  ([#1130](https://github.com/The-Verscienta/kiln_cms/issues/1130) · [long form](docs/changelog/v0.5.0.md#the-embed-page-now-sends-vary-accept-language))

- **Two separators in the form builder rendered as nothing.**
  ([#1130](https://github.com/The-Verscienta/kiln_cms/issues/1130) · [long form](docs/changelog/v0.5.0.md#two-separators-in-the-form-builder-rendered-as-nothing))

- **The sitemap escaped three characters where the feeds escaped five**.
  ([#502](https://github.com/The-Verscienta/kiln_cms/issues/502) · [long form](docs/changelog/v0.5.0.md#the-sitemap-escaped-three-characters-where-the-feeds-escaped-five))

- **A headless two-factor pending token is now single-use exactly, not
  best-effort**.
  ([#743](https://github.com/The-Verscienta/kiln_cms/issues/743) · [long form](docs/changelog/v0.5.0.md#a-headless-two-factor-pending-token-is-now-single-use-exactly-not-best-effort))

- **A client-chosen payload shape no longer crashes any editor LiveView** (#764,
  completing the sweep #894 started).
  ([#764](https://github.com/The-Verscienta/kiln_cms/issues/764), [#894](https://github.com/The-Verscienta/kiln_cms/issues/894) · [long form](docs/changelog/v0.5.0.md#a-client-chosen-payload-shape-no-longer-crashes-any-editor-liveview-764))

- **The site name rendered twice in the browser tab.**
  ([#559](https://github.com/The-Verscienta/kiln_cms/issues/559) · [long form](docs/changelog/v0.5.0.md#the-site-name-rendered-twice-in-the-browser-tab))

- **`safe_href/1` accepted `/\evil.com`.**
  ([#899](https://github.com/The-Verscienta/kiln_cms/issues/899) · [long form](docs/changelog/v0.5.0.md#safehref1-accepted-evilcom))

- **Duplicate content.**
  ([#471](https://github.com/The-Verscienta/kiln_cms/issues/471) · [long form](docs/changelog/v0.5.0.md#duplicate-content))

- **404 capture, paired with redirects.**
  ([#472](https://github.com/The-Verscienta/kiln_cms/issues/472) · [long form](docs/changelog/v0.5.0.md#404-capture-paired-with-redirects))

- **The editor PWA's web app manifest is localized.**
  ([#630](https://github.com/The-Verscienta/kiln_cms/issues/630) · [long form](docs/changelog/v0.5.0.md#the-editor-pwas-web-app-manifest-is-localized))

- **Auto-complete-on-publish is now configurable.**
  ([#501](https://github.com/The-Verscienta/kiln_cms/issues/501), [#818](https://github.com/The-Verscienta/kiln_cms/issues/818) · [long form](docs/changelog/v0.5.0.md#auto-complete-on-publish-is-now-configurable))

- **`mix kiln.audit.checkpoint --audit` walks the checkpoint run's predecessor
  links, and its structural half now runs without a witness.**
  ([#732](https://github.com/The-Verscienta/kiln_cms/issues/732) · [long form](docs/changelog/v0.5.0.md#mix-kilnauditcheckpoint---audit-walks-the-checkpoint-runs-predecessor-links-and))

- **Editorial claim checking.**
  ([#377](https://github.com/The-Verscienta/kiln_cms/issues/377) · [long form](docs/changelog/v0.5.0.md#editorial-claim-checking))

- **Beta testing program.**
  ([#59](https://github.com/The-Verscienta/kiln_cms/issues/59) · [long form](docs/changelog/v0.5.0.md#beta-testing-program))

- **"Add to release" from the content editor.**
  ([#836](https://github.com/The-Verscienta/kiln_cms/issues/836) · [long form](docs/changelog/v0.5.0.md#add-to-release-from-the-content-editor))

- **Content releases are bounded.**
  ([#837](https://github.com/The-Verscienta/kiln_cms/issues/837) · [long form](docs/changelog/v0.5.0.md#content-releases-are-bounded))

- **Content releases: bundled, atomically published groups of changes.**
  ([#500](https://github.com/The-Verscienta/kiln_cms/issues/500) · [long form](docs/changelog/v0.5.0.md#content-releases-bundled-atomically-published-groups-of-changes))

- **Event content: schedules, recurrence, and calendar output.**
  ([#480](https://github.com/The-Verscienta/kiln_cms/issues/480) · [long form](docs/changelog/v0.5.0.md#event-content-schedules-recurrence-and-calendar-output))

- **Rich embed cards: server-side oEmbed metadata.**
  ([#489](https://github.com/The-Verscienta/kiln_cms/issues/489) · [long form](docs/decisions/0010-embed-metadata-is-resolved-server-side-against-a-curated-provider-list.md))

- **Broken outbound links: a scheduled sweep and a site-wide report** — the
  other half of the link checker (#474), and the half with teeth.
  ([#474](https://github.com/The-Verscienta/kiln_cms/issues/474) · [long form](docs/changelog/v0.5.0.md#broken-outbound-links-a-scheduled-sweep-and-a-site-wide-report-the-other-half))

- **Broken internal links are flagged in the editor** — the deterministic half
  of the link checker.
  ([#474](https://github.com/The-Verscienta/kiln_cms/issues/474) · [long form](docs/changelog/v0.5.0.md#broken-internal-links-are-flagged-in-the-editor-the-deterministic-half-of-the))

- **A `gallery` block, and an `accordion` block that deliberately fires no
  structured data.**
  ([#482](https://github.com/The-Verscienta/kiln_cms/issues/482), [#403](https://github.com/The-Verscienta/kiln_cms/issues/403) · [long form](docs/changelog/v0.5.0.md#a-gallery-block-and-an-accordion-block-that-deliberately-fires-no-structured))

- **`reading_time_minutes` alongside `word_count`** on every content type, in
  the same places: the admin show view, JSON:API and GraphQL
  (`readingTimeMinutes`).
  ([#492](https://github.com/The-Verscienta/kiln_cms/issues/492) · [long form](docs/changelog/v0.5.0.md#readingtimeminutes-alongside-wordcount-on-every-content-type-in-the-same-places))

- **`word_count` now counts Unicode whitespace**, fixing a disagreement the new
  reading time would otherwise have made visible.
  ([#492](https://github.com/The-Verscienta/kiln_cms/issues/492) · [long form](docs/changelog/v0.5.0.md#wordcount-now-counts-unicode-whitespace-fixing-a-disagreement-the-new-reading))

- The `reading_time()` computed-field function now uses the same configured rate
  as `reading_time_minutes`.
  ([#492](https://github.com/The-Verscienta/kiln_cms/issues/492) · [long form](docs/changelog/v0.5.0.md#the-readingtime-computed-field-function-now-uses-the-same-configured-rate-as))

- **A manual delivery-cache purge.**
  ([#483](https://github.com/The-Verscienta/kiln_cms/issues/483) · [long form](docs/changelog/v0.5.0.md#a-manual-delivery-cache-purge))

- **A deployment behind a proxy with `TRUSTED_PROXIES` unset now says so.**
  ([#564](https://github.com/The-Verscienta/kiln_cms/issues/564) · [long form](docs/changelog/v0.5.0.md#a-deployment-behind-a-proxy-with-trustedproxies-unset-now-says-so))

- `TENANT_STRICT_HOST=true` rejects a request whose `Host` matches no
  organization instead of serving it the default org.
  ([#563](https://github.com/The-Verscienta/kiln_cms/issues/563), [#655](https://github.com/The-Verscienta/kiln_cms/issues/655) · [long form](docs/changelog/v0.5.0.md#tenantstricthosttrue-rejects-a-request-whose-host-matches-no-organization))

- Content updates take `add_tag_ids` and `remove_tag_ids` alongside the existing
  `tag_ids`.
  ([#521](https://github.com/The-Verscienta/kiln_cms/issues/521) · [long form](docs/changelog/v0.5.0.md#content-updates-take-addtagids-and-removetagids-alongside-the-existing-tagids))

- `mix docs` now builds a complete manual: the API reference for every module in
  `lib/`, the `mix kiln.*` task reference, and all 63 guides under `docs/`,
  grouped into a sidebar (Getting started, Authoring & editorial, APIs &
  headless, Operations & deployment, Security & access, and two archive groups
  for design records and point-in-time audits).
  ([#569](https://github.com/The-Verscienta/kiln_cms/issues/569) · [long form](docs/changelog/v0.5.0.md#mix-docs-now-builds-a-complete-manual-the-api-reference-for-every-module-in-lib))

- Content analytics now keeps a **daily view bucket** alongside the all-time
  counter, so the analytics dashboard shows a 7-day / 30-day trend chart and a
  per-item view count for the selected range.
  ([#555](https://github.com/The-Verscienta/kiln_cms/issues/555) · [long form](docs/changelog/v0.5.0.md#content-analytics-now-keeps-a-daily-view-bucket-alongside-the-all-time-counter))

- Recording a content view now emits a `[:kiln_cms, :analytics, :view]`
  `:telemetry` event (measurement `count`, metadata `type` and `content_id`),
  with a matching `kiln_cms.analytics.view.count` metric tagged by content type.
  ([#555](https://github.com/The-Verscienta/kiln_cms/issues/555) · [long form](docs/changelog/v0.5.0.md#recording-a-content-view-now-emits-a-kilncms-analytics-view-telemetry-event))

- `Kiln.Version` — a running instance can now report its release version, and
  the git SHA and build date baked in by the Dockerfile (`--build-arg GIT_SHA` /
  `BUILD_DATE`).
  ([#549](https://github.com/The-Verscienta/kiln_cms/issues/549) · [long form](docs/changelog/v0.5.0.md#kilnversion-a-running-instance-can-now-report-its-release-version-and-the-git))

- `mix kiln.update` — moves a downstream project's pinned Kiln checkout
  (submodule or fetched ref, at whatever path the project uses) to a tagged
  upstream release, reporting the changelog and any new migrations first.
  ([#594](https://github.com/The-Verscienta/kiln_cms/issues/594) · [long form](docs/changelog/v0.5.0.md#mix-kilnupdate-moves-a-downstream-projects-pinned-kiln-checkout-submodule-or))

- An admin-only update notice showing the running version against the latest
  upstream release, plus the command to apply it.
  ([#549](https://github.com/The-Verscienta/kiln_cms/issues/549) · [long form](docs/changelog/v0.5.0.md#an-admin-only-update-notice-showing-the-running-version-against-the-latest))

- `.tool-versions` is now the single source of truth for the Elixir/OTP
  toolchain.
  ([#604](https://github.com/The-Verscienta/kiln_cms/issues/604) · [long form](docs/changelog/v0.5.0.md#tool-versions-is-now-the-single-source-of-truth-for-the-elixirotp-toolchain))

- The update check is no longer nailed to this repo.
  ([#545](https://github.com/The-Verscienta/kiln_cms/issues/545) · [long form](docs/changelog/v0.5.0.md#the-update-check-is-no-longer-nailed-to-this-repo))

- Media stored on S3/MinIO is now uploaded with `Cache-Control: public,
  max-age=31536000, immutable`, so a CDN in front of the bucket can cache
  originals and variants indefinitely.
  ([#552](https://github.com/The-Verscienta/kiln_cms/issues/552) · [long form](docs/changelog/v0.5.0.md#media-stored-on-s3minio-is-now-uploaded-with-cache-control-public-max))

- Media stored on S3/MinIO is now uploaded with `Content-Disposition:
  attachment`, closing half the gap against Local-adapter media, which has
  always carried it.
  ([#553](https://github.com/The-Verscienta/kiln_cms/issues/553) · [long form](docs/changelog/v0.5.0.md#media-stored-on-s3minio-is-now-uploaded-with-content-disposition-attachment))

- **The remaining auth pages no longer render another tenant's branding.**
  ([#688](https://github.com/The-Verscienta/kiln_cms/issues/688), [#701](https://github.com/The-Verscienta/kiln_cms/issues/701), [#48](https://github.com/The-Verscienta/kiln_cms/issues/48) · [long form](docs/changelog/v0.5.0.md#the-remaining-auth-pages-no-longer-render-another-tenants-branding))

- **A client-chosen payload shape no longer crashes an editor LiveView.**
  ([#764](https://github.com/The-Verscienta/kiln_cms/issues/764), [#751](https://github.com/The-Verscienta/kiln_cms/issues/751) · [long form](docs/changelog/v0.5.0.md#a-client-chosen-payload-shape-no-longer-crashes-an-editor-liveview))

- **`KILN_STRICT_TEST=true` ran the test suite without strict tenancy, and said
  nothing.**
  ([#646](https://github.com/The-Verscienta/kiln_cms/issues/646), [#336](https://github.com/The-Verscienta/kiln_cms/issues/336) · [long form](docs/changelog/v0.5.0.md#kilnstricttesttrue-ran-the-test-suite-without-strict-tenancy-and-said-nothing))

- **Every `config/runtime.exs` line anchor in `docs/environment-variables.md`
  points at the right line again, and a test keeps it that way.**
  ([#610](https://github.com/The-Verscienta/kiln_cms/issues/610), [#645](https://github.com/The-Verscienta/kiln_cms/issues/645), [#657](https://github.com/The-Verscienta/kiln_cms/issues/657) · [long form](docs/changelog/v0.5.0.md#every-configruntimeexs-line-anchor-in-docsenvironment-variablesmd-points-at-the))

- **A rate-limited request now answers the same error envelope as everything
  else it sits in front of.**
  ([#750](https://github.com/The-Verscienta/kiln_cms/issues/750), [#744](https://github.com/The-Verscienta/kiln_cms/issues/744) · [long form](docs/changelog/v0.5.0.md#a-rate-limited-request-now-answers-the-same-error-envelope-as-everything-else))

- **`audit_anchor_every_write` no longer reports untouched documents as
  tampered.**
  ([#32](https://github.com/The-Verscienta/kiln_cms/issues/32), [#671](https://github.com/The-Verscienta/kiln_cms/issues/671) · [long form](docs/changelog/v0.5.0.md#auditanchoreverywrite-no-longer-reports-untouched-documents-as-tampered))

- **The collaborative-editing doc supervisor is bounded.**
  ([#655](https://github.com/The-Verscienta/kiln_cms/issues/655), [#676](https://github.com/The-Verscienta/kiln_cms/issues/676) · [long form](docs/changelog/v0.5.0.md#the-collaborative-editing-doc-supervisor-is-bounded))

- **`entries_versions` had no index on `version_source_id`.**
  ([#672](https://github.com/The-Verscienta/kiln_cms/issues/672) · [long form](docs/changelog/v0.5.0.md#entriesversions-had-no-index-on-versionsourceid))

- **History anchoring no longer resumes its incremental fold with a SQL
  `OFFSET`.**
  ([#598](https://github.com/The-Verscienta/kiln_cms/issues/598) · [long form](docs/changelog/v0.5.0.md#history-anchoring-no-longer-resumes-its-incremental-fold-with-a-sql-offset))

- **Artifacts fired before a surface-shape change are now migrated instead of
  serving the old shape forever.**
  ([#601](https://github.com/The-Verscienta/kiln_cms/issues/601), [#664](https://github.com/The-Verscienta/kiln_cms/issues/664), [#615](https://github.com/The-Verscienta/kiln_cms/issues/615) · [long form](docs/changelog/v0.5.0.md#artifacts-fired-before-a-surface-shape-change-are-now-migrated-instead-of))

- **`KilnCMSWeb.Tenant.current_org_id/1` raises on a missing `:current_org`
  assign** instead of quietly returning the default org.
  ([#563](https://github.com/The-Verscienta/kiln_cms/issues/563) · [long form](docs/changelog/v0.5.0.md#kilncmswebtenantcurrentorgid1-raises-on-a-missing-currentorg-assign-instead-of))

- **`DATABASE_SSL=True` no longer disables Postgres TLS.**
  ([#606](https://github.com/The-Verscienta/kiln_cms/issues/606) · [long form](docs/changelog/v0.5.0.md#databasessltrue-no-longer-disables-postgres-tls))

- Every on/off environment variable now goes through one parser,
  `KilnCMS.Config.Env` — seven call sites that previously shared no code, in
  five distinct parser shapes and three different unrecognized-value semantics.
  ([#607](https://github.com/The-Verscienta/kiln_cms/issues/607) · [long form](docs/changelog/v0.5.0.md#every-onoff-environment-variable-now-goes-through-one-parser-kilncmsconfigenv))

- **`PHX_SERVER=false` no longer starts the web server.**
  ([#642](https://github.com/The-Verscienta/kiln_cms/issues/642) · [long form](docs/changelog/v0.5.0.md#phxserverfalse-no-longer-starts-the-web-server))

- A blank `DATABASE_SSL_CACERTFILE=` configured `verify_peer` against an empty
  path, so `:ssl` could not read the bundle and **every database connection
  failed at boot** — the opposite of the "encrypt but skip verification"
  fallback that branch exists to provide.
  ([#642](https://github.com/The-Verscienta/kiln_cms/issues/642) · [long form](docs/changelog/v0.5.0.md#a-blank-databasesslcacertfile-configured-verifypeer-against-an-empty-path-so))

- `KILN_STAGING_FORCE` accepted only the literal `1`, so
  `KILN_STAGING_FORCE=true` read as *not* forced.
  ([#642](https://github.com/The-Verscienta/kiln_cms/issues/642) · [long form](docs/changelog/v0.5.0.md#kilnstagingforce-accepted-only-the-literal-1-so-kilnstagingforcetrue-read-as))

- The media library's responsive-variant list previews each variant inline
  instead of linking to it.
  ([#554](https://github.com/The-Verscienta/kiln_cms/issues/554) · [long form](docs/changelog/v0.5.0.md#the-media-librarys-responsive-variant-list-previews-each-variant-inline-instead))

### Security

- **Promoting a dynamic type no longer leaves its documents unwitnessed for a
  checkpoint interval**.
  ([#849](https://github.com/The-Verscienta/kiln_cms/issues/849), [#704](https://github.com/The-Verscienta/kiln_cms/issues/704) · [long form](docs/changelog/v0.5.0.md#promoting-a-dynamic-type-no-longer-leaves-its-documents-unwitnessed-for-a))

- **A form's embed allowlist is now the form's, not the deployment's**.
  ([#648](https://github.com/The-Verscienta/kiln_cms/issues/648), [#562](https://github.com/The-Verscienta/kiln_cms/issues/562) · [long form](docs/decisions/0006-a-forms-embed-allowlist-belongs-to-the-form-not-to-the-deployment.md))

- **A CSP source may no longer wildcard a public suffix.**
  ([#1130](https://github.com/The-Verscienta/kiln_cms/issues/1130) · [long form](docs/changelog/v0.5.0.md#a-csp-source-may-no-longer-wildcard-a-public-suffix))

- **A form's embed allowlist survives duplication.**
  ([#1130](https://github.com/The-Verscienta/kiln_cms/issues/1130) · [long form](docs/changelog/v0.5.0.md#a-forms-embed-allowlist-survives-duplication))

- **Webhook delivery now goes through `KilnCMS.SafeFetch`**.
  ([#753](https://github.com/The-Verscienta/kiln_cms/issues/753) · [long form](docs/decisions/0008-outbound-fetches-go-through-kilncmssafefetch-which-pins-the-resolved-address.md))

- **`mix kiln.audit.verify` can now fail a run it previously passed, and no
  longer calls a chain "intact" when its attestation stops short of the head.**
  ([#811](https://github.com/The-Verscienta/kiln_cms/issues/811), [#666](https://github.com/The-Verscienta/kiln_cms/issues/666) · [long form](docs/changelog/v0.5.0.md#mix-kilnauditverify-can-now-fail-a-run-it-previously-passed-and-no-longer-calls))

- **Demoting, offboarding or erasing a user now drops their live sockets.**
  ([#655](https://github.com/The-Verscienta/kiln_cms/issues/655), [#775](https://github.com/The-Verscienta/kiln_cms/issues/775), [#675](https://github.com/The-Verscienta/kiln_cms/issues/675) · [long form](docs/changelog/v0.5.0.md#demoting-offboarding-or-erasing-a-user-now-drops-their-live-sockets))

- **An editor can no longer clear an admin-set block field by omitting it.**
  ([#51](https://github.com/The-Verscienta/kiln_cms/issues/51), [#566](https://github.com/The-Verscienta/kiln_cms/issues/566) · [long form](docs/changelog/v0.5.0.md#an-editor-can-no-longer-clear-an-admin-set-block-field-by-omitting-it))

- **Registration, password-reset and magic-link forms are bounded per client
  address.**
  ([#715](https://github.com/The-Verscienta/kiln_cms/issues/715), [#724](https://github.com/The-Verscienta/kiln_cms/issues/724) · [long form](docs/changelog/v0.5.0.md#registration-password-reset-and-magic-link-forms-are-bounded-per-client-address))

- **The OpenAPI document and Swagger explorer are no longer served in production
  by default.**
  ([#330](https://github.com/The-Verscienta/kiln_cms/issues/330), [#567](https://github.com/The-Verscienta/kiln_cms/issues/567) · [long form](docs/changelog/v0.5.0.md#the-openapi-document-and-swagger-explorer-are-no-longer-served-in-production-by))

- **A bracketed query parameter no longer 500s a public route.**
  ([#700](https://github.com/The-Verscienta/kiln_cms/issues/700), [#744](https://github.com/The-Verscienta/kiln_cms/issues/744), [#751](https://github.com/The-Verscienta/kiln_cms/issues/751) · [long form](docs/changelog/v0.5.0.md#a-bracketed-query-parameter-no-longer-500s-a-public-route))

- **The two sign-in gates no longer carry their own copy of the pending-token
  plumbing.**
  ([#726](https://github.com/The-Verscienta/kiln_cms/issues/726), [#745](https://github.com/The-Verscienta/kiln_cms/issues/745) · [long form](docs/changelog/v0.5.0.md#the-two-sign-in-gates-no-longer-carry-their-own-copy-of-the-pending-token))

- **A password that stops at the code prompt no longer clears the account's
  sign-in budget.**
  ([#478](https://github.com/The-Verscienta/kiln_cms/issues/478), [#742](https://github.com/The-Verscienta/kiln_cms/issues/742) · [long form](docs/changelog/v0.5.0.md#a-password-that-stops-at-the-code-prompt-no-longer-clears-the-accounts-sign-in))

- **A second-factor lockout now tells the owner.**
  ([#478](https://github.com/The-Verscienta/kiln_cms/issues/478), [#714](https://github.com/The-Verscienta/kiln_cms/issues/714), [#742](https://github.com/The-Verscienta/kiln_cms/issues/742), [#726](https://github.com/The-Verscienta/kiln_cms/issues/726), [#727](https://github.com/The-Verscienta/kiln_cms/issues/727), [#757](https://github.com/The-Verscienta/kiln_cms/issues/757), [#728](https://github.com/The-Verscienta/kiln_cms/issues/728) · [long form](docs/changelog/v0.5.0.md#a-second-factor-lockout-now-tells-the-owner))

- **The three TOTP actions on `/editor/settings` are now budgeted, so a stolen
  session can't grind the six digits that gate them.**
  ([#714](https://github.com/The-Verscienta/kiln_cms/issues/714), [#715](https://github.com/The-Verscienta/kiln_cms/issues/715), [#754](https://github.com/The-Verscienta/kiln_cms/issues/754), [#727](https://github.com/The-Verscienta/kiln_cms/issues/727) · [long form](docs/changelog/v0.5.0.md#the-three-totp-actions-on-editorsettings-are-now-budgeted-so-a-stolen-session))

- **`POST /api/auth/sign_in` no longer skips the second factor.**
  ([#714](https://github.com/The-Verscienta/kiln_cms/issues/714), [#726](https://github.com/The-Verscienta/kiln_cms/issues/726) · [long form](docs/changelog/v0.5.0.md#post-apiauthsignin-no-longer-skips-the-second-factor))

- **History anchors verify as a chain, not just at the head.**
  ([#597](https://github.com/The-Verscienta/kiln_cms/issues/597), [#666](https://github.com/The-Verscienta/kiln_cms/issues/666), [#591](https://github.com/The-Verscienta/kiln_cms/issues/591) · [long form](docs/decisions/0003-history-anchors-verify-as-a-chain-and-an-unjudgeable-anchor-floors-the-chain.md))

- **A LiveView join with no URL is refused instead of skipping every router
  gate.**
  ([#688](https://github.com/The-Verscienta/kiln_cms/issues/688) · [long form](docs/decisions/0004-a-liveview-join-that-matches-no-route-is-refused-rather-than-mounted-ungated.md))

- **The session cookie is `__Host-`-prefixed in production.**
  ([#490](https://github.com/The-Verscienta/kiln_cms/issues/490), [#686](https://github.com/The-Verscienta/kiln_cms/issues/686) · [long form](docs/decisions/0005-the-production-session-cookie-is-host--prefixed-with-no-dual-read-window.md))

- **The shared token preview wears the requesting site's branding too.**
  ([#680](https://github.com/The-Verscienta/kiln_cms/issues/680) · [long form](docs/changelog/v0.5.0.md#the-shared-token-preview-wears-the-requesting-sites-branding-too))

- **Error pages now wear the requesting site's branding, not the default
  org's.**
  ([#48](https://github.com/The-Verscienta/kiln_cms/issues/48), [#656](https://github.com/The-Verscienta/kiln_cms/issues/656) · [long form](docs/changelog/v0.5.0.md#error-pages-now-wear-the-requesting-sites-branding-not-the-default-orgs))

- **`TENANT_STRICT_HOST` refusals no longer cost a database lookup every time.**
  ([#659](https://github.com/The-Verscienta/kiln_cms/issues/659) · [long form](docs/changelog/v0.5.0.md#tenantstricthost-refusals-no-longer-cost-a-database-lookup-every-time))

- **The strict-host 404 is documented as the tenant-name oracle it is.**
  ([#659](https://github.com/The-Verscienta/kiln_cms/issues/659) · [long form](docs/changelog/v0.5.0.md#the-strict-host-404-is-documented-as-the-tenant-name-oracle-it-is))

- **The collaborative-editing socket now authorizes every join against the
  document it names.**
  ([#332](https://github.com/The-Verscienta/kiln_cms/issues/332), [#655](https://github.com/The-Verscienta/kiln_cms/issues/655) · [long form](docs/changelog/v0.5.0.md#the-collaborative-editing-socket-now-authorizes-every-join-against-the-document))

- **History anchors chain to each other by id and digest, narrowing the
  laundering route in #597.**
  ([#597](https://github.com/The-Verscienta/kiln_cms/issues/597), [#666](https://github.com/The-Verscienta/kiln_cms/issues/666) · [long form](docs/changelog/v0.5.0.md#history-anchors-chain-to-each-other-by-id-and-digest-narrowing-the-laundering))

- **A malformed `TRUSTED_PROXIES` no longer takes the node down.**
  ([#564](https://github.com/The-Verscienta/kiln_cms/issues/564) · [long form](docs/changelog/v0.5.0.md#a-malformed-trustedproxies-no-longer-takes-the-node-down))

- `TENANT_STRICT_HOST` is read with `Config.Env.fetch/1` rather than `flag/2`,
  so leaving the variable unset no longer overwrites a project overlay's `config
  :kiln_cms, :tenant_strict_host, true` with `false` — which would have turned
  strict host matching off silently, in production, on the multi-org deployment
  most likely to have set it.
  ([#653](https://github.com/The-Verscienta/kiln_cms/issues/653) · [long form](docs/changelog/v0.5.0.md#tenantstricthost-is-read-with-configenvfetch1-rather-than-flag2-so-leaving-the))

- The site header on `/` and `/developers` now renders the requesting
  organization's logo and name.
  ([#563](https://github.com/The-Verscienta/kiln_cms/issues/563), [#662](https://github.com/The-Verscienta/kiln_cms/issues/662), [#656](https://github.com/The-Verscienta/kiln_cms/issues/656) · [long form](docs/changelog/v0.5.0.md#the-site-header-on-and-developers-now-renders-the-requesting-organizations-logo))

- **Embeddable forms no longer default to `frame-ancestors *`.**
  ([#562](https://github.com/The-Verscienta/kiln_cms/issues/562) · [long form](docs/changelog/v0.5.0.md#embeddable-forms-no-longer-default-to-frame-ancestors))

- A malformed `EMBED_ORIGINS` now closes the policy instead of widening it.
  ([#562](https://github.com/The-Verscienta/kiln_cms/issues/562) · [long form](docs/changelog/v0.5.0.md#a-malformed-embedorigins-now-closes-the-policy-instead-of-widening-it))

- An allowlist now keeps `'self'`.
  ([#562](https://github.com/The-Verscienta/kiln_cms/issues/562) · [long form](docs/changelog/v0.5.0.md#an-allowlist-now-keeps-self))

## [0.1.0]

Long form: [docs/changelog/v0.1.0.md](docs/changelog/v0.1.0.md) —
the 0.1.0 entries as they were written when each change merged.
Every summary line below that was shortened links to its own entry there.

First tagged release. Everything before this point shipped untagged on `main`;
downstream projects pinned arbitrary SHAs, and there was no way for a deployed
instance to say which Kiln it was running.

This release adds no features of its own — it establishes the version baseline
that `mix kiln.update` compares against.

### Upgrade notes

- If your project pins a SHA from before this tag, your first update is the only
  one that can't be described by a changelog diff.
  ([long form](docs/changelog/v0.1.0.md#if-your-project-pins-a-sha-from-before-this-tag-your-first-update-is-the-only))

[Unreleased]: https://github.com/The-Verscienta/kiln_cms/compare/v1.7.0...HEAD
[1.7.0]: https://github.com/The-Verscienta/kiln_cms/compare/v1.6.0...v1.7.0
[1.6.0]: https://github.com/The-Verscienta/kiln_cms/compare/v1.5.1...v1.6.0
[1.5.1]: https://github.com/The-Verscienta/kiln_cms/compare/v1.5.0...v1.5.1
[1.5.0]: https://github.com/The-Verscienta/kiln_cms/compare/v1.4.0...v1.5.0
[1.4.0]: https://github.com/The-Verscienta/kiln_cms/compare/v1.3.0...v1.4.0
[1.3.0]: https://github.com/The-Verscienta/kiln_cms/compare/v1.2.1...v1.3.0
[1.2.1]: https://github.com/The-Verscienta/kiln_cms/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/The-Verscienta/kiln_cms/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/The-Verscienta/kiln_cms/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/The-Verscienta/kiln_cms/compare/v0.12.1...v1.0.0
[0.12.1]: https://github.com/The-Verscienta/kiln_cms/compare/v0.12.0...v0.12.1
[0.12.0]: https://github.com/The-Verscienta/kiln_cms/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/The-Verscienta/kiln_cms/compare/v0.10.0...v0.11.0
[0.10.0]: https://github.com/The-Verscienta/kiln_cms/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/The-Verscienta/kiln_cms/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/The-Verscienta/kiln_cms/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/The-Verscienta/kiln_cms/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/The-Verscienta/kiln_cms/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/The-Verscienta/kiln_cms/releases/tag/v0.5.0
[0.1.0]: https://github.com/The-Verscienta/kiln_cms/releases/tag/v0.1.0
