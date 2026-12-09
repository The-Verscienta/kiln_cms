# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Fixed

<a id="audiences-save-keeps-later-changes"></a>

- **An audiences save on the Accounts page writes only the boxes the admin changed (#3394).** The panel posted the boxes it showed and `SiteAudiences.set/4` stored exactly that set, so anything written to the membership after the page rendered was overwritten: a second admin's save, a billing recompute, an approval.
  - Each box now has a hidden `shown_<audience>` twin recording what it showed. The save sends the difference (`SiteAudiences.change/5`) to a new `OrgMembership` action, `:change_audiences`, which locks the account's row, then re-reads the membership `FOR UPDATE`, and adds and removes on the row as it stands. Its session eviction is sent after the commit. A save that changes nothing writes nothing ("No audiences changed."); an account with no membership on the site still gets one on the first save.
  - A payload without the `shown_*` keys (a page loaded before the upgrade) is refused with an "out of date" error and the panel reloads with the stored audiences.
  - Like every membership write, `:change_audiences` is a standing platform admin's alone: site admins, temporary platform admins, the account itself and system actors are refused (`docs/policy-matrix.md`). The code interface is `Accounts.change_membership_audiences/3`.
  - Billing's recompute (`KilnCMS.Billing.Entitlements`) now reads the account's memberships `FOR UPDATE`, in id order, after the account's row, so it and a console save take turns on a row instead of writing over each other.
  - `SiteAudiences.set/4`, which writes an exact set, is unchanged for remote-console use.
