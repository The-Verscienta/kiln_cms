# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Added

<a id="restore-sh-decrypts-age-backups"></a>

- **`scripts/restore.sh` restores encrypted (`.age`) backups, and `scripts/backup.sh verify` checks them with the server's key (part of #3824).** Nothing writes an encrypted backup yet; the readers ship first, so that every release that can write one can also read it back.
  - **`restore.sh db`, `drill` and `media`** decrypt with the private key in the file `RESTORE_IDENTITY_FILE` names, or else the backup server's own `BACKUP_ENCRYPTION_KEY_FILE` or `BACKUP_ENCRYPTION_KEY` (both of those set is refused). For each file: the sidecar is checked over the encrypted bytes, then the file is decrypted once into nothing, which authenticates all of it, so a wrong key (the message gives the key id of the key used) or a damaged or truncated file stops there, before anything reads it. The bytes are then streamed into `pg_restore` (its listing and the load) or `tar` (the safety listing and the extraction). No decrypted copy is written to disk, and the key is never on a command line or in the output.
  - **With no key set**, an encrypted file is refused as before, and the refusal now says how to set `RESTORE_IDENTITY_FILE`. An encrypted media set given a key but no sidecar now gets the same warning, `RESTORE_REQUIRE_CHECKSUM=1` refusal and `RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1` rule as a plaintext one.
  - **`backup.sh verify`** with `BACKUP_ENCRYPTION_KEY_FILE` or `BACKUP_ENCRYPTION_KEY` set decrypts the newest dump and media parts the same way and lists them (`pg_restore --list`, `tar -tzf`): `dump: ok (decrypted with the key from BACKUP_ENCRYPTION_KEY_FILE)`. Without a key it stays checksum-only, now printed as `encrypted (age), and this host has no key (BACKUP_ENCRYPTION_KEY_FILE): checksum only`. With both key variables set, or a `_FILE` that can't be read, `verify` fails whatever the newest backup is.
  - **Host requirement:** decrypting needs `age` 1.3 or later and `age-keygen` on the host's `PATH`; the scripts check it with a post-quantum round trip before they decrypt anything, and `restore.sh db` and `drill` before they read the target. The image doesn't include `age` and doesn't need it: it runs neither script. Debian 13's `age` package is 1.2.1 and Ubuntu 24.04's is older, so install an upstream release.
  - The in-app readers (`bin/backup verify`, `bin/backup preflight`) don't decrypt yet. No migration; nothing changes for plaintext backups. See [Restoring an encrypted backup](../backups.md#restoring-an-encrypted-backup) and the amended [ADR 0112](../decisions/0112-backups-are-encrypted-as-age-files-to-post-quantum-recipients-and-only-the-ml-kem-key-expansion-is-kilns-own-code.md).

## Fixed

<a id="upsert-role-granted"></a>

- **No false `role_granted` from a membership that already existed (#3921).** The billing recompute and `KilnCMS.Accounts.LegacyAffiliation.ensure_default_membership` create a site membership as an upsert that changes nothing on conflict, so that two writers racing for one account don't abort each other's transaction. When the row was already there, the upsert hands it back unchanged. `KilnCMS.Security.Changes.RecordRoleChange` still treated it as a new membership and recorded `role_granted` naming that row's role. After a race or a repeat run, the security log showed a grant that never happened, and it could read `admin`.
  - The change now records nothing for a create whose returned row is not the row the insert generated: same id check as `audiences_changed` (#3395). A membership the upsert does insert still records `role_granted` as before.
  - The false entries could not grant access: the upsert wrote nothing. Entries already in the log stay there. A `role_granted` with `via: legacy_carry` or no actor, for an account whose membership predates the event, may be one of these.
  - No migration, no setting.
