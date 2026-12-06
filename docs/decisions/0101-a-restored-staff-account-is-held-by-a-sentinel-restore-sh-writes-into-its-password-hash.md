# 0101. A restored staff account is held by a sentinel `restore.sh` writes into its password hash

- **Status** — accepted (2026-12-05).
- **References** — the follow-up to
  [GHSA-pqfq-cxvh-5563](https://github.com/The-Verscienta/kiln_cms/security/advisories/GHSA-pqfq-cxvh-5563),
  whose fix ended a restored database's sessions, keys and invitations and
  listed passwords, passkeys and roles as not yet covered; the owner's
  decisions of 2026-12-05 (hold staff accounts, not demote them; keep one named
  admin; a held account loses its password and passkeys; a held database is
  never served by an older release). Two pull requests ship it in one
  release: the app side (`KilnCMS.Accounts.RestoreHold`, the doors, the
  approval) and the `scripts/restore.sh` side, which writes the hold.
  [ADR 0042](0042-backup-sh-re-implements-the-media-planner-in-bash-and-both-change-in-the-same-pull-request.md)
  for the pattern of a bash script repeating an app rule, kept in step by
  tests.
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Security ([long form](../changelog/unreleased.md#restore-holds-staff-accounts)).

## The problem

A database restore brings back every account as it stood when the backup was
taken. The editor removed since the backup is an editor again. The admin
whose password leaked since has that password again, and the passkey that was
revoked is registered again. Ending sessions and keys, which the restore
already does, doesn't touch any of that: the old credentials can simply sign
in afresh.

So after a restore, staff accounts must be **held**: unable to sign in until a
platform admin, who knows what changed since the backup, approves each one.
One admin, named by the operator, is kept so somebody can do the approving.

The hard part is where the hold lives. It has to:

- work on a dump from any release `restore.sh` accepts, which today is every
  Kiln dump ever made, back to the first auth migration;
- be in place before any node serves the database, with no window across
  nodes that start before or after migrations, or several nodes at once;
- create no schema, because `restore.sh` must not write tables or columns the
  Ash migrations and resource snapshots don't know about;
- survive the routine jobs that sweep tokens and accounts.

## Decision

- **The hold is a sentinel in `users.hashed_password`.** `restore.sh` writes
  `!kiln-restore-held:YYYYMMDDTHHMMSSZ` into each held account's
  `hashed_password` and deletes its passkeys, with plain, fixed SQL, in one
  transaction, before it exits. `hashed_password` is `text NOT NULL` and has
  existed in every dump that has accounts, so the hold needs nothing a dump
  might lack. The timestamp is when the hold was taken; the accounts console
  shows it.
- **bcrypt refuses the sentinel on every release.** bcrypt_elixir's
  `checkpass_nif` fails, without raising, on any stored value that is not a
  bcrypt hash and is at most 60 bytes; the leading `!` can never begin one.
  So even a release that knows nothing of holds refuses a held account's
  password. `KilnCMS.Accounts.RestoreHold.max_bytes/0` pins the 60-byte bound.
- **"Held" means `starts_with(hashed_password, '!kiln-restore-held:')`.**
  `RestoreHold.held?/1` asks it of a struct or row, `RestoreHold.held_id?/1`
  of an id, and `User`'s private `restore_held?` calculation in a filter.
  `KilnCMS.Accounts.AccountLock` reads it under the row lock.
- **The app refuses a held account at every door that mints a session.**
  Each door refuses it the way it refuses an unknown account, so a stranger
  can't learn that an account is held:
  - the sign-in reads (`Preparations.RefuseRestoreHeld` on the sign-in token
    exchange, magic link, remember-me, passkey, site single sign-on and API
    key reads);
  - the password read, which bcrypt already refuses, is padded with
    `Bcrypt.no_user_verify/0` so a held account fails in the time a wrong
    password takes;
  - the OIDC upsert (`Changes.RegisterWithSso`), a site's single sign-on
    admission, the anonymous reset and magic-link requests
    (`User.:get_unheld_by_email`), the reset mail
    (`KilnCMS.Accounts.PasswordResetMail`), an invitation's accept, and the
    second-factor exchange (`KilnCMS.Accounts.PendingSignIn`);
  - the collaboration socket and the socket re-check;
  - two backstops under all of them: `User.:get_by_subject`, which every
    token-borne request loads through, filters a held account out, and
    `Token.:store_token` refuses a session or remember-me token for one
    (`Changes.RefuseRestoreHeldToken`, which emits a telemetry event when
    it fires, because firing means a door missed).
- **Nothing but the approval and an erasure may write a held row's password.**
  Any write of `hashed_password` would lift the hold silently, so
  `Changes.RefuseRestoreHeld` refuses a held row on every `User` update that
  could write one: password change and reset, an invitation's accept, the
  magic-link and SSO takeovers, confirmation, and two-step enrollment. A
  drift test fails when a new action that can write the column is on neither
  list. `KilnCMS.Beta.Round` refuses a held seat for the same reason.
- **The approval is its own action.** `User.:approve_restore_hold` is a
  standing platform admin's alone (`StandingAdminOnly`), refused while the
  console shares an origin, and decided on the locked row, so a second click
  can't overwrite a password set since. It replaces the sentinel with
  `RestoreHold.unusable_hash/0`, records `restore_hold_approved` in the
  instance log in the same transaction, and after the commit emails a link to
  set a new password. It changes no role, membership, grant or second factor.
- **Roles are untouched, so `/setup` stays closed.**
  `KilnCMS.Accounts.Bootstrap.bootstrapped?/0` asks only whether an admin row
  exists, and must never ask whether it is held: a restore that holds every
  admin would otherwise reopen the anonymous first-run wizard. The last-admin
  guard (`Validations.NotLastAdmin`) asks the stricter question, whether
  another standing admin can sign in, so the kept admin can't lock the
  instance out by demoting themselves.
- **The staff rule lives twice.** `restore.sh` decides in SQL which accounts
  are staff, which repeats in bash what `KilnCMS.Accounts.Scoping` and
  `KilnCMS.Accounts.RoleGrant` decide in Elixir. As in ADR 0042, the two
  change in the same pull request, and tests compare the script's held set
  with the app's answer on a real migrated database.

## Rejected

- **A new column, `users.restore_held_at`.** An older dump has no such
  column, so there is nowhere to write the hold. `restore.sh` may not add
  one: hand-made schema that the Ash migration would later collide with.
- **Refusing dumps older than the migration that adds a hold column.** Every
  backup taken before this release would be refused for months, and rolling
  back to a pre-upgrade backup is the common restore.
- **Hold rows in `tokens`**, the one table every dump has. Routine sweeps
  rewrite it: `RevokeAllTokens` and `log_out_everywhere`, signing everyone
  out, the nightly expiry purge. Any of them would silently lift or delete a
  hold, so it would fail open.
- **A marker `restore.sh` writes, applied by the app at boot.** Protection
  would then depend on boot order on every node: migrations first, a lock
  across nodes, nothing serving before the apply. An older release would
  ignore the marker entirely, so not even the password would be held, and a
  failed apply would be a crash loop.
- **Demoting held accounts to viewer and storing what they had.** Lossy and
  hard to undo across memberships, grants and audiences, and not what the
  owner decided ("hold", not "demote").
- **`hashed_password = NULL`.** The column is `NOT NULL`.
- **A random bcrypt hash written by the script.** Bash has no bcrypt, and
  `pgcrypto` would need `CREATE EXTENSION`, which is schema.
- **Holding through `anonymized_at`, `confirmed_at = NULL` or a rewritten
  email.** Older releases read those as erasure or as an unconfirmed account
  open to takeover by magic link.
- **Filtering `User.:get_by_email`.** About a dozen callers use it, including
  the duplicate-address check, invitations and site single sign-on, and they
  must still find a held account. The anonymous requests got their own
  lookup, `:get_unheld_by_email`, instead.

## Consequences

- An older release enforces only half the hold: it refuses the password and
  finds no passkey, but accepts magic links, reset links and single sign-on
  for a held account, has no approval page, and leaks through timing that a
  password fails fast. So a held database must not be served by a release
  older than the one this ships in. To roll back to an older release after a
  restore, restore without holding and review the accounts by hand.
- Every new way of setting a password or minting a session has to refuse a
  held account. The drift tests and the `token_refused` telemetry event catch
  a missed one; the event's purpose is to be alerted on.
- A held account's passkeys are gone for good; its owner registers them again
  after approval. Its SSO identity links and authenticator app are kept.
- The staff rule is maintained in SQL as well as Elixir, and a new column
  that grants access must be taught to `restore.sh` in the same pull request.

## Addendum: background work and the hold

- **A held account keeps its tier, so background work checks the hold
  itself.** A restore brings back `oban_jobs` as they stood in the backup,
  and those jobs run once the app starts. The hold is checked where a held
  account is a recipient or the subject of the work: the notice and alert
  rosters (`KilnCMS.Accounts.Scoping.recipients_with_tier/2`,
  `platform_admins/0`, `site_member_admins/1`), the mention roster, queued
  mail (`KilnCMS.Accounts.mail_recipient/1` skips it as `:held`, and the
  mail is dropped, not deferred), queued pushes, and a rule task's
  assignee. It is also checked in the one job that acts as a user:
  `KilnCMS.CMS.Workers.SlugRegenerationWorker` cancels a run whose admin is
  held, erased or no longer admin of the site.
- **Not by giving a held account no tier.** Changing
  `Scoping.effective_tier/2` would show held accounts as having no access on
  the accounts console, where the approver needs to see their roles; fail a
  release a held admin started that touches a block field limited to some
  editors, because the release's writes carry that admin as their actor and
  `Changes.EnforceBlockFieldPolicy` exempts admins by tier; refuse edits to
  a task assigned to a held account (`Validations.AssigneeIsEditor`); and
  drop held people from `:user` fields.
  It is also the demotion the owner rejected ("hold, not demote"). So
  `Scoping.users_with_tier/2` is unchanged (pickers and validation), and
  `recipients_with_tier/2` is that roster less held accounts (who to
  notify). A release a held admin started still goes live, attributed to
  them.
- **`restore.sh` needs `psql` 15 or later when it keeps an admin.** It
  passes the kept admin's address to `psql` in the environment and reads it
  with `\getenv`, so the address never appears on a command line or in SQL
  text.

## When to revisit

- If `restore.sh` stops supporting dumps from before some migration, a real
  column for the hold becomes possible, and this record would be superseded.
- If Kiln stops using bcrypt for passwords, the "refused on every release"
  property must be re-proved for the new hash: the sentinel has to fail
  verification without raising.
