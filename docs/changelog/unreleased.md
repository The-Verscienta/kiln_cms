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
