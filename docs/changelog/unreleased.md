# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Breaking

<a id="delete-takes-no-attributes"></a>

- **Trashing content takes no content attributes, so GraphQL's `deletePage(id:)`, `deletePost(id:)`, `deleteEntry(id:)` and each generated type's `delete<Type>(id:)` need no `input` (#3579).** The `:destroy` action declared no `accept`, so it inherited the content resource's `default_accept`: the 17 attributes `:update` takes. AshArchival turns that destroy into an `UPDATE` that sets `archived_at`, so every value sent was written onto the row as it was trashed, past everything `:update` attaches (the optimistic lock, `SlugAvailable`, `PathAliasValid`, `SeoUrls`, `RecordSlugRedirect`, the search text), and came back with the row on restore. GraphQL derived the delete input from those attributes, so it *required* `title` and `slug` (and `typeDefinitionId` for an entry): a client that only wanted to trash a record had to send its current values.
  - **Now.** `:destroy` has `accept []`. The GraphQL input holds only the optional `expectedLockVersion`, so `input` can be left out. A query that still names an attribute fails GraphQL validation (`Argument "input" has invalid value … In field "title": Unknown field.`) and trashes nothing; a code-interface call that names one is refused with `NoSuchInput`. JSON:API `DELETE` never passed attributes to the action and is unchanged.
  - **Why a minor release.** [ADR 0084](../decisions/0084-a-minor-release-may-tighten-a-documented-write-when-the-old-input-corrupted-data-or-bypassed-review.md): the old input changed content with none of the checks an edit runs. Only admins can trash, and they can write those fields through `update*`, so nothing was exposed that an admin could not already change; the bug was the shape of the API and unchecked writes.
  - **What to do.** Drop `input` from delete mutations, or keep only `expectedLockVersion` in it. To change a record and trash it, update it first.
  - **Before and after.**

    ```graphql
    # Before: the input was required, and its attributes were written.
    mutation ($id: ID!, $input: DeletePageInput!) {
      deletePage(id: $id, input: $input) { result { id } errors { message } }
    }
    # variables: {"id": "…", "input": {"title": "About", "slug": "about"}}

    # After: the id alone.
    mutation ($id: ID!) {
      deletePage(id: $id) { result { id } errors { message } }
    }
    ```
||||||| b2601232c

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
