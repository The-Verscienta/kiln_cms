# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Fixed

<a id="editor-typed-field-shape"></a>

- **A map or list in a number, date, select, people or plugin-typed custom field no longer crashes the content editor (#3687).** #3643 read such a value as empty in string, text and URL custom fields only. Every other single-valued field the editor draws as one scalar control still put it in the input's `value=` (or `to_string/1` for a select or people picker), and the editor's LiveView crashed for that user. v1.15.0 shipped this as a known issue.
  - The rule is now the input's shape, not a list of types: `KilnCMSWeb.ContentEditor.StringParams.scalar_input?/1` is true for a single-valued core scalar (`:string`, `:text`, `:url`, `:integer`, `:float`, `:boolean`, `:date`, `:datetime`, `:select`, `:user`) and for any `Kiln.FieldType`, built-in or plugin, with no composite parts, except `:json` and `:key_value`, whose inputs render a structure as text. A plugin type added later is covered without a change here.
  - A posted map or list in such a field becomes `nil` in `validate` and `save`, as #3643 does for strings. This also keeps a plugin type's `cast/2` from being handed a map it may not expect.
  - A stored one (raw SQL, an old backup, a field whose type changed from `:json`) never passed the save-time checks, so the panel and group and flexible cells draw it as empty through `StringParams.input_value/2`. The stored value is untouched until the record is saved.
  - Composite types (`:range`, `:address`, `:geolocation`, …), `:json`, `:key_value`, `:media`, `:group`, `:flexible` and every `multiple` field keep the structure they post.

<a id="audiences-save-keeps-later-changes"></a>

- **An audiences save on the Accounts page writes only the boxes the admin changed (#3394).** The panel posted the boxes it showed and `SiteAudiences.set/4` stored exactly that set, so anything written to the membership after the page rendered was overwritten: a second admin's save, a billing recompute, an approval.
  - Each box now has a hidden `shown_<audience>` twin recording what it showed. The save sends the difference (`SiteAudiences.change/5`) to a new `OrgMembership` action, `:change_audiences`, which locks the account's row, then re-reads the membership `FOR UPDATE`, and adds and removes on the row as it stands. Its session eviction is sent after the commit. A save that changes nothing writes nothing ("No audiences changed."); an account with no membership on the site still gets one on the first save.
  - A payload without the `shown_*` keys (a page loaded before the upgrade) is refused with an "out of date" error and the panel reloads with the stored audiences.
  - Like every membership write, `:change_audiences` is a standing platform admin's alone: site admins, temporary platform admins, the account itself and system actors are refused (`docs/policy-matrix.md`). The code interface is `Accounts.change_membership_audiences/3`.
  - Billing's recompute (`KilnCMS.Billing.Entitlements`) now reads the account's memberships `FOR UPDATE`, in id order, after the account's row, so it and a console save take turns on a row instead of writing over each other.
  - `SiteAudiences.set/4`, which writes an exact set, is unchanged for remote-console use.
||||||| b2601232c
