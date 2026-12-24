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
