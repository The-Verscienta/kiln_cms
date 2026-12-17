# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Fixed

<a id="upsert-role-granted"></a>

- **No false `role_granted` from a membership that already existed (#3921).** The billing recompute and `KilnCMS.Accounts.LegacyAffiliation.ensure_default_membership` create a site membership as an upsert that changes nothing on conflict, so that two writers racing for one account don't abort each other's transaction. When the row was already there, the upsert hands it back unchanged. `KilnCMS.Security.Changes.RecordRoleChange` still treated it as a new membership and recorded `role_granted` naming that row's role. After a race or a repeat run, the security log showed a grant that never happened, and it could read `admin`.
  - The change now records nothing for a create whose returned row is not the row the insert generated: same id check as `audiences_changed` (#3395). A membership the upsert does insert still records `role_granted` as before.
  - The false entries could not grant access: the upsert wrote nothing. Entries already in the log stay there. A `role_granted` with `via: legacy_carry` or no actor, for an account whose membership predates the event, may be one of these.
  - No migration, no setting.
