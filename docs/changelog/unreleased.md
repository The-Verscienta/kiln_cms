# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="backup-encryption-recipient-cap-upgrade"></a>

- **`BACKUP_ENCRYPTION_RECIPIENT` and `BACKUP_ENCRYPTION_KEY` together now allow at most 16 keys, and a node set with more doesn't boot (part of #3824).** The variables shipped in 1.16.0 with no limit. The count is of the combined list: each recipient given once, however often it is repeated, plus the key's own recipient in key mode. The boot error names the variables, never a value: "BACKUP_ENCRYPTION_RECIPIENT gives 17 recipients (with the key's own, from BACKUP_ENCRYPTION_KEY_FILE); at most 16 are allowed. Backups are not written in plaintext instead; remove some." `scripts/backup.sh db`, `media` and `all` refuse the same count before they dump.
  - **Why 16.** A backup records the key ids of every key it was encrypted to, and an artifact holds at most 16 (`KilnCMS.Backups.Artifact`), so a backup to more could not say which keys open it.
  - **Before you upgrade,** count the keys on every node and remove some if there are more than 16. No migration; rolling back lifts the cap.

<a id="backup-encryption-mixed-versions-upgrade"></a>

- **Turn backup encryption on only after every node runs this release: a node on an older release ignores the setting for the backups it starts or resumes itself (part of #3824).** A 1.17.x node reads the encryption variables but never applies them.
  - **Mixed cluster.** Each backup records, when it starts, the keys it is encrypted to, and every later step seals to them on whichever node runs it. Those later steps are queued under step names older releases don't know (`sealed:dump`, `sealed:archive`, …), so an older node that fetches one waits (30 s at a time, up to 20 times), then gives it back and in the end cancels it, writing nothing; a node on this release runs it in the meantime. An encrypted backup is never finished in plaintext. A backup an older node starts itself is plaintext, though: upgrade every node, then set the variables and restart.
  - **Rollback.** Rolled back to 1.17.x with the variables still set, new backups are plaintext again, and nothing says so: the Settings tab shows the old "Not applied to backups yet" note. A backup this release started encrypted and left running ends canceled on 1.17.x, with nothing written in plaintext. Don't **resume** such a backup from a 1.17.x node: its own resume rebuilds the dump and media in plaintext beside the `.age` files. Start a fresh backup instead, or resume it after upgrading again. If a node on this release later meets a step an older release queued for that backup, it fails the backup rather than mixing the two. Encrypted backups already written stay encrypted, and 1.17.x can't decrypt them: restore them with this release's tools or with `age` 1.3 or later ([Restoring an encrypted backup](../backups.md#restoring-an-encrypted-backup)).
  - No migration. A host that runs `scripts/backup.sh` from cron is on whatever copy of the script it has: update it with the release, or its backups stay plaintext.

<a id="api-key-last-used-upgrade"></a>

- **One migration adds the nullable `api_keys.last_used_at` column (#2523).** It only adds a column, so a node on the previous release ignores it.
  - Existing keys start with no recorded use, so until each key's next request the security posture's **API keys** check counts it from its creation date. Right after the upgrade, every key created more than 90 days ago shows as unused and the check reads **Review**; each key clears on its next request.
  - No new setting, nothing breaking. See the [API key entry](#api-key-last-used).

<a id="registration-expiry-upgrade"></a>

- **Two migrations add nullable columns, `site_registration.expire_unconfirmed_after_days` and `org_memberships.expired_at`, and a new daily job, `KILN_REGISTRATION_EXPIRY_CRON` (`20 4 * * *`), is scheduled by default (#2515).** Nothing changes for any site until a standing admin sets the number of days on **Registrations**; the job does nothing on a site without it.
  - `org_memberships.expired_at` marks a registration the expiry rejected, so it can [go back in the queue](#registration-requeue) once the applicant confirms. Existing rows get `NULL`: every rejection made before the upgrade reads as an admin's, and nothing re-queues it.
  - `KILN_REGISTRATION_EXPIRY_CRON=false` (or any off-spelling) leaves the job unscheduled. The setting is then kept but nothing is turned away, and the Registrations page says "The expiry job is turned off on this server" beside it.
  - The migrations only add columns. A node on the previous release neither shows the setting nor runs the job, and saving the Registrations settings there leaves a stored value as it was. Rolling the pin back stops the expiry; rows it already rejected stay rejected, and the previous release neither re-queues them nor offers the applicant the button. A confirmation handled by a node on the previous release during a rolling deploy does not re-queue either; the applicant can still ask from `/account` once the new release serves them.
  - See the [feature entry](#registration-expiry) and [`KILN_REGISTRATION_EXPIRY_CRON`](../environment-variables.md).

## Added

<a id="backups-encrypted-at-creation"></a>

- **Backups are encrypted when they are written (part of #3824, ADR 0112).** With `BACKUP_ENCRYPTION_KEY_FILE` (or `BACKUP_ENCRYPTION_KEY`) or `BACKUP_ENCRYPTION_RECIPIENT` (or its `_FILE`) set, every new backup's data files are age files to every configured key: the in-app dump and media parts (**Back up now**, schedules, console backups, the backups before an editor operation), the pre-migrate dump, and `scripts/backup.sh db`, `media` and `all`. With none set, nothing changes: same names, same bytes. The readers that decrypt these files ship in the same release (entries below), so every release that writes one can read it back.
  - **Files.** Each is its plaintext name with `.age` added (`kiln-db-<stamp>.dump.age`, `kiln-media-<stamp>.part01.tar.gz.age`). Sidecar lines and manifest `sha256` are of the ciphertext, and each manifest entry adds `"encrypted": true` and `key_ids`, the full `sha256:` ids of every key. The off-site copy and every destination get the `.age` files. Backups taken before stay plaintext; nothing re-encrypts them.
  - **One decision per backup.** An in-app backup's start step reads the setting once and records the recipients (public keys only) in its work state; every later step seals to those, on whichever node runs it. Its log opens with "Encrypting this backup's files to N key(s): …" and the short ids. A backup resumed after the setting changed (on, off, other keys) is refused, "Resume refused: backup encryption … is set differently from when it started …": start a fresh backup. A recent dump is reused before migrations only when it matches the setting.
  - **Fail closed.** Configured but unusable (no ML-KEM-768 in the app, recipients that can't be read, more than 16 keys, no `age` 1.3 for `backup.sh`, a bad recipient) fails the backup at its start, before anything is written; a file that can't be sealed fails its step without a retry. Nothing is written in plaintext instead, and every message names the variable, never its value.
  - **How.** `pg_dump` and `tar` still write a plaintext file first, owner-only from the moment it is created: a dump written to a pipe has no data offsets, and `pg_restore -j` could not restore it in parallel. The file is checked (`pg_restore --list`, `tar -tzf`), encrypted into the `.age` file's own `.partial`, its size checked against the plaintext's, and only then is the plaintext removed and the `.age` file renamed into place. Before migrations, encrypting counts against `BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES`.
  - **Disk.** Encrypting needs about twice a dump's size free, and a media set's size plus its largest part; the free-space checks of the app and `backup.sh` ask for that.
  - **`scripts/backup.sh`** reads the same four variables with the app's rules and needs `age` 1.3 or later and `age-keygen` on the host whenever one is set; it checks with a post-quantum round trip before it dumps. Recipients reach `age` through a pipe, and the key only `age-keygen -y`'s standard input, never a command line or a file. Cron needs the variables on its own line.
  - **Settings.** A set encryption row now carries the note **Applied to new backups** in place of **Not applied to backups yet**.
  - **Error reports.** A backup step's Sentry events now drop their stack frames' variables (`KilnCMS.Jobs.PrivateArgs.frames_private?/1`), since a frame can hold the plaintext being sealed; its arguments stay.
  - No migration. Upgrade order, the 16-key cap and the rollback hazard: [Upgrade notes](#backup-encryption-mixed-versions-upgrade). How to turn it on: [Encrypting backups](../backups.md#encrypting-backups).

<a id="api-key-last-used"></a>

- **API keys record their last use (#2523).** Each API key now records the last time it authenticated a request, on every surface that takes a key: JSON:API, GraphQL, `/mcp`, the change feed, the visual-editing bridge socket and `POST /api/keys/rotate`. The time is written at most once an hour per key.
  - **Operations → API keys** shows it in a new **Last used** column ("Never" for a key that hasn't been used).
  - The security posture page's **API keys** check (`core.api_keys`) now flags a key **not used for 90 days**, counting from its creation if it has never been used, instead of any key created more than 180 days ago. A key used every day no longer turns the check to Review just for being old. The 365-day expiry finding is unchanged.
  - The check's JSON facts gain `unused_for_90_days`; `older_than_180_days` is still reported but no longer changes the result.
  - Recording a use never fails a request; the first request per key each hour makes one short inline write, and a failed write is tried again a minute later. A rotated key's successor starts with no recorded use.
  - See *API keys* in [security-posture.md](../security-posture.md), *API keys (third-party access)* in [api.md](../api.md) and the [upgrade note](#api-key-last-used-upgrade).

<a id="sdk-security-notices"></a>

- **Security notices for the plugin SDK (#2626).** A security notice on kilncms.dev that named `kiln_plugin`, the plugin SDK built into Kiln, used to match nothing: the core check read only `kiln_cms`, and the plugin check read only installed plugins. **Security notices for Kiln** (`core.security_notices`) now also places those notices against the SDK version this build loaded.
  - When a notice lists affected ranges per package, the check reads the SDK's own range.
  - A covering notice is **Fix now** at any severity: "A security notice covers the plugin SDK this Kiln bundles (kiln_plugin 1.7.0)." Updating Kiln updates the SDK.
  - A notice that can't be placed, or an SDK version that can't be read while a notice names it, is **Unknown**.
  - The JSON report gains the facts `sdk_version`, `sdk_affected`, `sdk_unplaceable` and `sdk_notices`. System's **Updates** card shows the same answer and now links to the guide.
  - [ADR 0117](../decisions/0117-a-security-notice-matches-on-its-affected-range-alone-and-patched-versions-are-only-displayed.md) records the rule for every notice: the affected range alone decides, and patched versions are only displayed. No migration, no setting. See *Security notices for Kiln* in [security-posture.md](../security-posture.md).

<a id="people-list-field"></a>

- **A person (`:user`) custom field can hold several people (#2681).** Choose **Several people** on a User field, and optionally set **How many people** (`min_items`/`max_items`).
  - Each person a writer adds is checked against the site's people; a refusal names the position, for example "item 2 must be a person on this site". A person listed twice is kept once, and the editor's order is kept.
  - Someone who has since left the site stays in the list, shown as **Unavailable**, until an editor removes them; adding them again later is refused.
  - The field is private, like any person field. Readers allowed to see it can filter with `has`, `has_all`, `has_none` and `count`; it can't be sorted.
  - Narrowing the field back to **One person** keeps the first person of each list.
  - No migration. See *Let a person field hold several people* in [extending-content.md](../extending-content.md).

<a id="list-field-columns"></a>

- **List fields in the content list and in exports (#2679).** Lists of values, multiple selects and lists of people can be picked as content list columns. A cell shows the items joined with ", ".
  - The filter row offers **Has**, **Doesn't have**, **Number of items** (an exact count) and **is empty**. Lists of date-times offer only the last two.
  - CSV export joins the items with `"; "` and applies the formula-injection guard to each text item, so `=cmd; mint` exports as `'=cmd; mint`. JSON export gives the list as an array.
  - List fields that saved column choices used to leave out now appear in the column picker. Nothing is added to a saved view by itself.
  - See [extending-content.md](../extending-content.md).

<a id="formulas-read-lists"></a>

- **Formulas read list fields (#2682).** `sum`, `avg` (new), `min` and `max` spread a list into its items. `count` (new) counts the items that are not blank.
  - `min` and `max` compare numbers; when there is no number, they compare dates and date-times, applying any offset first.
  - `join(" / ", tags)` puts the separator between the items.
  - Anywhere a list is read as text (interpolation, `upcase`, a title template), its items are joined with ", ". A title can read "Mint, Sage blend". A slug pattern's `[field:tags]` slugifies the items: `mint-sage`.
  - This changes what existing formulas, titles and slugs produce; see the [Changed entry](#formulas-read-lists-change). See *Read a list in a formula* in [extending-content.md](../extending-content.md).

<a id="registration-expiry"></a>

- **A site can turn away unconfirmed registrations automatically (#2515).** **Registrations → Settings** has a new field, **Turn away unconfirmed registrations after (days)**, 1 to 365, blank (*Never*) by default. Once a day, every waiting registration on the site whose applicant hasn't confirmed their address and registered more than that many days ago is rejected, so a wave of bot sign-ups clears itself.
  - **The account is always kept**, whatever **When you reject someone** says: an erasure can't be undone and takes a standing admin who saw it announced (ADR 0024). Nobody is emailed. A confirmed applicant is never touched, and one who confirms while the run is going is skipped, checked under the account's lock.
  - **Only a standing admin sets it**, a site admin or a platform admin: the rejections run daily, long after a temporary grant ends. A temporary admin sees the field greyed out and can still save the other settings. A change from one through `CMS.save_site_registration`, `update_site_registration` or `reset_site_registration` is refused with "can only be changed by a standing admin — a temporary admin cannot turn registrations away automatically".
  - Turning it on also turns away everyone already waiting longer than the number of days, at the next run. At most 1,000 rows per site per run, oldest first. The page's intro says when it is on.
  - Each row records *Registration rejected* (`registration_rejected`) with no person, `outcome` `kept` and the new metadata key `expired` `true`.
  - For developers: `SiteRegistration.expire_unconfirmed_after_days`, `RegistrationPolicy.settings/1`'s `expire_unconfirmed_after_days` key, `Registrations.expire_unconfirmed/2`, `Registrations.expiry_cap/0` and `Registrations.ExpiryWorker` (`run/0`, `enabled?/0`). `OrgMembership` `:expire_registration` (`Accounts.expire_registration/2`) is system-only: it admits the `:registration_expiry` system actor and nobody else, a platform admin included.
  - See *Turn away unconfirmed registrations automatically* in [account-administration.md](../account-administration.md#turn-away-unconfirmed-registrations-automatically), and the [upgrade note](#registration-expiry-upgrade).

<a id="registration-requeue"></a>

- **A registration the expiry turned away goes back in the queue once the applicant confirms their address (#2515).** The expiry rejects applicants for not confirming in time, not on anyone's judgement, so confirming later puts them back under **Waiting for approval** and the site's standing admins are told, as for any newly confirmed applicant. An admin's own rejection is never undone this way.
  - **Through the confirmation link, automatically.** Every expired registration of the applicant's goes back to waiting before the admins are told, so the notice, the email and the `registration_pending` alert cover it. Only the link does this: it asks for the password the applicant signed up with, so it proves the registrant as well as the mailbox. A password reset, a magic link, a single sign-on takeover or accepting an invitation with a password confirms the address but re-queues nothing, because whoever holds the mailbox may not be the person who registered.
  - **Ask to be considered again, on `/account`.** An applicant who confirmed one of those other ways sees "Your registration on (site) expired before your address was confirmed." with an **Ask to be considered again** button. It puts the row back ("You're back on the waiting list. An administrator will decide your registration."), records `registration_confirmed` (which raises the `registration_pending` alert) and tells the admins. An applicant still unconfirmed reads "Your registration on (site) expired because your email address wasn't confirmed. Confirm it to be considered again.", with the **Send a new confirmation email** button, which now also works when the expired registration is their only one.
  - **An invitation overrides an expiry**, whether it was sent before or after it: the expiry decided nothing about the person. An admin's rejection is still overruled only by a newer invitation.
  - **Turned away automatically.** On the **Rejected** tab, a row the expiry rejected carries that badge. An approval clears the mark.
  - Each re-queue records *Registration awaiting approval* (`registration_queued`) with the new metadata key `requeued` `true` and no `method`, so it raises no alert of its own. The person is the applicant when they asked, and none (the system) after the link.
  - For developers: `OrgMembership.expired_at` (not on any API), `OrgMembership` `:requeue_expired_registration` (`Accounts.requeue_expired_registration/2`), `Registrations.requeue_expired/1`, `Registrations.requeue_own/3` and `Registrations.expired?/1`; `Registrations.page/2` entries gain `expired?`, and the account export's `site_memberships` entries gain `expired_at`. The action admits the `:registration_expiry` system actor or the applicant on their own row, nobody else, a platform admin included. It refuses with `RegistrationRefused` reason `:not_expired` (a row not rejected by the expiry), `:unconfirmed` or `:erased`.
  - See *Turn away unconfirmed registrations automatically* in [account-administration.md](../account-administration.md#turn-away-unconfirmed-registrations-automatically), and the [upgrade note](#registration-expiry-upgrade).

## Changed

<a id="formulas-read-lists-change"></a>

- **Formulas, titles and slugs now read list fields instead of skipping them (#2682).** A formula, title template or slug pattern that read a list field used to treat it as empty. It now reads the items, as described in [Formulas read list fields](#formulas-read-lists).
  - Stored computed values are not backfilled: each record picks up the new value on its next save (or fire). The field page's formula note says so too.

<a id="reject-dialog-predicts-erasure"></a>

- **On a site that erases unconfirmed applicants it rejects, the reject dialog now says whether each account is erased or kept (#2515).** It used to say "erased if it's used for nothing besides this registration, and kept otherwise; you'll see which".
  - A single row reads "The account is erased: …" or "The account is kept, since it's used for more than this registration, …". **Reject selected** says how many of the selected accounts are erased and how many kept, or "No account is erased; every one is kept."
  - The answer is worked out when the list loads, never with the reason an account is kept (it may be on another site). The rejection still checks again when you confirm, and the message afterwards says what happened. A row the dialog said is kept is never erased, even if it has become erasable since.
  - `Registrations.page/2` takes `predict_erasure: true` and sets each entry's new `erases?`; `bulk_reject/3` takes `:erase_ids` to limit erasure to those rows. `Registrations.Erasure.advisory_erasable_ids/2` is the batched, unlocked check behind it: advisory only, never for a decision.
  - See [Erase unconfirmed applicants you reject](../account-administration.md#erase-unconfirmed-applicants-you-reject).

<a id="notification-links-same-console"></a>

- **A registration notice or a security log retention notice opens in place when you read it on the console it links to (#2515).** These notices link to a site's own console host, and the bell and the inbox followed them with a full page load even on that same console. They now navigate live when the link's scheme, host and port are the current console's, and keep the full page load for another console. `KilnCMS.Notifications.Link.destination/2` makes the choice for both.

## Fixed

<a id="posture-registration-pending"></a>

- **The "Security alerts reach someone" posture check no longer counts Registration waiting as carried by bell or email (#2515).** The `registration_pending` alert goes only by webhook: the site's admins hear about a waiting registration through the registration notice instead, which goes to its standing admins whatever the alert settings say.
  - The kind now reaches someone when an endpoint subscribes to it, or when the registration notice has a recipient (a standing platform admin, or a member whose standing role on the site is admin). A site where it reaches nobody reads **Review**, with **Fix** on **Team**. Before, a site whose admins got bell alerts passed even with no one to get the notice, and a webhook-only site read **Review** for it even when its standing admins got the notice.
  - A site whose only kind on is **Registration waiting** is no longer "every alert kind unticked".
  - The check's facts gain `webhook_only_kinds`, `registration_notice_recipients` and `unheard_webhook_only_kinds`; `uncovered_kinds` no longer counts webhook-only kinds. `KilnCMS.Security.Alerts.webhook_only_kinds/0` lists them.
  - See *Security alerts* in [security-posture.md](../security-posture.md#security-alerts).
