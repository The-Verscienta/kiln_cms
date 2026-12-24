# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="form-mail-link-upgrade"></a>

- **With `KILN_CRYPTO_PROFILE=pq_required`, form notification mail stops holding the submitted answers after this upgrade (#3826).** Each form now has a setting for what its notification contains. Every existing form starts on "This installation's default", and under `pq_required` that is only a link to the form's entries. Under `pq_preferred`, the default profile, nothing changes: forms go on mailing the answers.
  - **Before you upgrade, check who receives each form's mail.** Only an administrator of the site can open the entries. Someone who isn't one, such as whoever reads a shared front-desk inbox, gets a link they can't open. Change **Notify email** to an administrator's address, or decide who will check the **Entries** tab. To list the forms on every site: `SELECT o.slug, f.name, f.notify_email FROM forms f JOIN organizations o ON o.id = f.org_id WHERE f.notify_email <> '';`
  - **To go on mailing the answers of one form,** open it after the upgrade, go to **Notifications**, set **What the email contains** to **The submitted answers**, and click **Save**.
  - **Rolling deploy.** A node on the previous release ignores the setting and mails the answers. Don't rely on the link until every node runs this release.
  - **Rolling back.** The previous release mails the answers for every form with a **Notify email**, queued and retrying mail included. First clear that address on the forms whose answers must not be mailed. Letting the `mail` queue drain covers only the mail already waiting. See [Rolling back past form mail without the answers](../releasing.md#rolling-back-past-form-mail-without-the-answers).
  - One expand-only migration, `add_form_notify_contents`, adds a column with a default. No new environment variable.

<a id="site-own-human-verification-keys-upgrade"></a>

- **Decide whether site admins may add a human-verification provider to their forms (#2505).** After the upgrade a site admin can add a provider's script (Cloudflare's or Google's) to their own public pages, even where you configured no provider, unless you set `CHALLENGE_FORMS=false`. It also makes your servers call that provider. `CHALLENGE_FORMS=false` also stops every form that asks for a check today. Otherwise allow outbound HTTPS to `challenges.cloudflare.com` and `www.recaptcha.net`. The migration only adds a table, `site_challenge_settings`. Ask site admins to save keys only once every node runs the new release. Rolling back is safe: the older release ignores the table, and every site's forms use your provider again, or ask for nothing if you have none.

<a id="erasure-backfill-paid-memberships"></a>

- **Check the log for paid memberships that erased accounts still held (#3991).** Ten minutes after the first boot, a background job cancels them in Kiln and removes the payment provider's identifiers and the operator's note. Nothing is canceled at the provider, so a subscription may still be billed. For each membership that wasn't canceled and had a subscription, the log says `erasure backfill canceled paid membership` with the membership's id and site. Find the subscription in the provider's dashboard by the `membership_id` in its metadata, and cancel it there.

## Added

<a id="backup-setup-encryption-step"></a>

- **Backup setup has an Encryption step (#3824).** Encrypting backups arrived in 1.18 with only environment variables and a guide. The setup page (`/editor/backups/setup`, platform admins) now helps you get a key and says what to do with it. It is the fourth of five steps, before **First backup**, so the first backup can already be encrypted.
  - **Two ways to a key.** Make one offline with `age-keygen -pq` and paste its public `age1pq1…` recipient into **Check a recipient** (recommended: the secret never reaches the server). Or click **Generate a key here**: the key is shown once, to download or copy, and the page goes on only after you confirm you saved it. Kiln doesn't keep it.
  - **Public key only is the recommended setup.** The server then can't read its own old backups, and neither can anyone who takes it over. The guide used to recommend a key on the server plus an offline one; it now lists that as the simpler, less safe choice ([compare them](../backups.md#encrypting-backups)). Nothing changes for a site already set up either way.
  - **Then what to set.** The page shows the variable and value to set on every node, by the mode the node is already in, and reminds you that cron's `scripts/backup.sh` needs the same variable. It sets nothing itself: the step reads **Done** after you set the variable and restart. It reports only the node serving the page.
  - **Recommended, not required.** With encryption off, setup still finishes and the overview shows no reminder. A finished setup says "They aren't encrypted: encrypting them is recommended."
  - **When it won't generate.** Generating is off while the console shares its address with your organizations' sites (`KILN_CONSOLE_HOST` unset and more than one organization), and on a server whose OpenSSL has no ML-KEM-768, where a backup key would stop the boot.
  - **Losing the key loses the backups encrypted to it.** Keep it somewhere that doesn't depend on the server.
  - No migration and no new setting. Rolling back removes the step and leaves your encryption settings as they are.
  - Steps: [Make a backup key on the setup page](../backups.md#make-a-backup-key-on-the-setup-page). Changing a key, routinely or after a leak: [Backup encryption keys](../secrets-rotation.md#backup-encryption-keys).

<a id="form-mail-without-answers"></a>

- **A form's notification email can leave the submitted answers out (#3826).** Mail crosses relays whose key exchange Kiln can't choose, so a form that collects health or other sensitive data is better off mailing only that something arrived. The builder's **Notifications** tab has a new setting, **What the email contains**.
  - **Three choices.** "This installation's default", which says in brackets what it is; "The submitted answers"; and "Only a link to the form's entries in Kiln". The default is the answers, or the link under `KILN_CRYPTO_PROFILE=pq_required`.
  - **What the link-only mail says.** Its subject is "New form submission on" and the site's name, and its link opens the form's **Entries** tab. It leaves out the answers, the field names, the visitor's address and the form's name, because a form's name can say as much as an answer.
  - **Who can open the link.** Only an administrator of the site.
  - **When it applies.** The choice is read when the mail is sent, so a change also covers mail that is queued or retrying. The mail that holds the answers is unchanged.
  - **What it doesn't cover.** The visitor's confirmation email still carries each answer its text names with a `[field:…]` token (the tab says so when that applies), and the `form.submitted` webhook still carries every answer.
  - **For developers.** `KilnCMS.CMS.Form` has a public `notify_contents` attribute (`:default`, `:include` or `:omit`), accepted by `CMS.create_form` and `CMS.update_form`. `KilnCMS.Forms.NotificationContents.include?/2` gives the answer for a form. The form builder also opens on the tab named in `?tab=`, such as `/editor/forms/<id>?tab=entries`.
  - Upgrading or rolling back: [the upgrade note](#form-mail-link-upgrade). Steps: [Choose what the notification contains](../forms.md#choose-what-the-notification-contains).

<a id="custom-where-several-conditions"></a>

- **A JSON:API query string can carry several `custom_where` conditions (#2912).** Number them from `0`: `custom_where[0][name]=price&custom_where[0][int][gt]=10&custom_where[1][name]=color&custom_where[1][string][eq]=red`. This form used to be a `400`. A record has to meet every condition. It works on the list, the published feed, the search routes and `/{id}`, takes `_or` / `_and` / `_not` groups, and keeps the same limits as GraphQL's `customWhere` (10 conditions at the top of the list). The numbers only set the order, so gaps are fine. The unnumbered `custom_where[][…]` form still works and still holds one condition; don't mix the two in one request. See [Typed conditions](../json-api.md#typed-conditions-custom_where).

<a id="site-own-human-verification-keys"></a>

- **A site admin can give their site's public forms their own human-verification provider and keys, or turn the check off for the whole site (#2505).** Until now every site used the operator's one provider account, whose key had to list every site's domain. **Configure → Integrations → Human verification** (`/editor/human-verification`) now takes a provider (Turnstile, reCAPTCHA v2, or the plugin's the operator names), a site key and a secret key, and can test the saved secret. Sign-in and registration keep the operator's keys on every site. With its own keys, a site's forms accept checks completed on that site's hosts and on `CHALLENGE_HOSTNAMES`, not on other sites' hosts. Settings that are saved but can't be used never take the check off: entries are held in Spam and the form builder says why. In that state a form's schema can have `"challenge": null` while submissions answer `"challenge": "held"`. The verify telemetry event gains `source` (`:site` or `:operator`). The secret is encrypted under `SECRET_KEY_BASE` and is never shown again. See [A site's own keys](../human-verification.md#a-sites-own-keys).

## Changed

<a id="crawler-resolver-health"></a>

- **Crawler verification: an answered PTR query means the resolver works (#2840).** The 404 guard needs to know whether a DNS silence is one address's doing or this node's own resolver failing. A lookup whose PTR query was answered but whose forward query was not used to count as "no answer", though the resolver had just answered. It now counts as an answer, for the health check, for its canary and for the "20 DNS lookups in a row" warning. A PTR query that errors, or a lookup killed at its 3-second deadline, is still no answer.
  - **With `KILN_SCANNER_BLOCKING` on, this counts more claims during a partial DNS failure.** A lookup's own PTR answer vouches for the resolver when its IPv6 `/64` is marked. So a forward query that fails for a name outside the engine's documented crawl hosts, or that a slow PTR answer cut short, marks the `/64` even if the canary had found the resolver failing. A slow resolver can cause this for genuine crawlers too.
  - **The log warning can stay silent** on a node whose reverse queries work and whose forward queries fail. Watch `kiln_cms_crawler_verification_lookup_count{result=~"timeout|error"}` instead.
  - [ADR 0054](../decisions/0054-in-crawler-verification-a-silence-the-claimant-controls-counts-against-it-and-one-the-vendor-controls-does-not.md) and [ADR 0086](../decisions/0086-an-ipv6-64-that-produced-claimant-controlled-negative-evidence-loses-the-404-exemption-for-unproven-claims.md) record the rule and its costs.

<a id="scrub-staff-text"></a>

- **The staging scrub removes staff free text (#2976).** A scrubbed clone used to keep comment bodies, task notes and who granted a content consent, so a name or address typed there reached staging even though the author's account was anonymized. Each comment body and task note now reads `[removed by the staging scrub]`, and a consent's `grantor` and `note` are cleared. Threads, replies, resolved state, task status and due dates stay, and so do a consent's kind, date and `reference`, so content cleared on production still passes the publish gate on the clone. The staff note on every paid membership is cleared too, and a scrub that stopped part-way still queues staging's signing key when it's run again. The summary has three new counts: `comment_bodies_redacted`, `task_notes_redacted` and `content_consents_cleared`. [What the scrub keeps](../staging-environments.md#what-the-scrub-keeps) lists the staff text that is still kept. A clone scrubbed by an earlier version keeps its text until it is scrubbed again.

<a id="semantic-neighbors-rename"></a>

- **`KilnCMS.Search.semantic_neighbours/3` is now `semantic_neighbors/3` (#2840).** The old name still works and warns at compile time. An overlay or plugin that calls it should switch.

## Fixed

<a id="crawler-claim-release"></a>

- **A failing rate limiter no longer leaves a crawler's address pending (#2840).** When the limiter failed while a lookup's caps were charged, the address stayed marked as being looked up for about 4 seconds, with no lookup running. The mark is now released at once.

<a id="newsletter-subscriber-buttons"></a>

- **The newsletter page's subscriber buttons follow the policies (#2993).** *Remove* and *Confirm* on `/editor/newsletter` were shown on every row, whoever was looking. The actions have always refused anyone below admin, so nothing could be changed, but someone who lost the admin role with the list still open was offered buttons that would fail. The page now asks `can_destroy_subscriber?` and `can_confirm_subscriber?` each time it loads the list, once for the list rather than once per row.

<a id="erasure-fails-closed"></a>

- **An erasure that can't end paid memberships fails (#3991).** Erasing an account cancels its paid memberships and removes the payment provider's identifiers from them. If that cancellation was refused, the result was dropped and the erasure reported success, with the membership as it was. Now a refused or failed read or cancellation, on any site, rolls the whole erasure back and returns an error, so it can be run again. The log names the site, never a provider id. Revoking the account's sign-in tokens is checked the same way.
  - **Accounts erased earlier are repaired.** `KilnCMS.Accounts.ErasureBackfill` finds any membership of an erased account that isn't canceled, or still holds a provider customer id, a subscription id or an operator's note, cancels it in Kiln and clears all three. Its result has a new count, `billing_memberships`.
  - A membership that had already ended keeps its original `canceled_at` when the account is erased.
  - `Accounts.anonymize_user/2` returns `{:error, _}` where an Ash error in one of its steps used to raise.
