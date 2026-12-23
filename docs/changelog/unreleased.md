# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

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
