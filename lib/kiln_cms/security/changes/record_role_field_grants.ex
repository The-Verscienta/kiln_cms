defmodule KilnCMS.Security.Changes.RecordRoleFieldGrants do
  @moduledoc """
  The `:role_field_grants_changed` audit event (#3800) of a custom role whose
  per-field grants (`field_grants`, `field_read_grants`) changed: which fields
  the role's members may write, and which private fields they may see. Built on
  `KilnCMS.Security.Changes.Record`, in the transaction, so the event commits
  or rolls back with the grants (a `mix kiln.fields.import --grants` dry run
  leaves none).

  Declared on `Accounts.Role`'s `:create`, `:update` and `:destroy`. Written
  only when a grant really changed: a rename of the role, a type-scope edit,
  the same entries in another order, and a create or delete of a role without
  field grants write nothing.

  A custom field rename moves the entry naming the field in every role as a
  system write in SQL (`KilnCMS.CMS.Changes.RenameFieldReferences`), so it
  does not come through here. It changes no access and is not recorded.

  The target is the role (target type `role`). The event lands in the log of
  the role's own site, whichever site the acting admin is viewing.

  Metadata, counts only, never a field, type or role name:

    * `change` - `"created"`, `"updated"` or `"deleted"`: what was done to the
      role;
    * `added` / `removed` - grant entries put in and taken out, over both maps;
    * `write_types` / `read_types` - content types whose write or read grant
      changed;
    * `widened` - whether the role allows anything it did not before (`widened?/2`).
  """
  use Ash.Resource.Change

  alias KilnCMS.Security.Changes.Record
  alias KilnCMS.Security.FieldGrantChange

  @impl true
  def change(changeset, _opts, context) do
    Record.change(
      changeset,
      [
        type: &type/2,
        # A role is not tenant-scoped: its site is the one it names.
        tenant: fn role, _changeset -> role.org_id end,
        target: fn role, _changeset -> {"role", role.id} end,
        metadata: &metadata/2
      ],
      context
    )
  end

  defp type(role, changeset) do
    if role |> pairs(changeset) |> FieldGrantChange.changed?(),
      do: :role_field_grants_changed
  end

  defp metadata(role, changeset) do
    pairs = pairs(role, changeset)

    pairs
    |> FieldGrantChange.counts()
    |> Map.merge(%{
      "change" => change_name(changeset.action.type),
      "widened" => Enum.any?(pairs, fn {old, new} -> widened?(old, new) end)
    })
  end

  @doc """
  Whether going from the grant map `old` to `new` allows something `old` did
  not, on the role's own terms (`KilnCMS.Security.FieldGrantChange.widened?/2`).

  The role is judged by itself. A member's own grants, and the account's,
  decide with the role's (`KilnCMS.Accounts.Scoping`): `false` does not say
  that nobody gained anything, as a role's entry for a type takes the place of
  a narrower one on the account.
  """
  @spec widened?(map(), map()) :: boolean()
  defdelegate widened?(old, new), to: FieldGrantChange

  defp change_name(:create), do: "created"
  defp change_name(:update), do: "updated"
  defp change_name(:destroy), do: "deleted"

  defp pairs(role, changeset) do
    for grant <- FieldGrantChange.attributes(),
        do: {before(changeset, grant), now(role, changeset, grant)}
  end

  # An update's data is the row as it was read, which the `UPDATE` checks is
  # still so (`Accounts.Changes.GrantsUnchangedSinceRead`); a destroy's is
  # re-read under its lock.
  defp before(%{action: %{type: :create}}, _grant), do: %{}
  defp before(changeset, grant), do: FieldGrantChange.grants(changeset.data, grant)

  defp now(_role, %{action: %{type: :destroy}}, _grant), do: %{}
  defp now(role, _changeset, grant), do: FieldGrantChange.grants(role, grant)
end
