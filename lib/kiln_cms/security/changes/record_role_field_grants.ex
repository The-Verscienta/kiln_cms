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

  @grants [:field_grants, :field_read_grants]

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
    if Enum.any?(@grants, &(before(changeset, &1) != now(role, changeset, &1))),
      do: :role_field_grants_changed
  end

  defp metadata(role, changeset) do
    [{write_before, write_now}, {read_before, read_now}] =
      maps = for grant <- @grants, do: {before(changeset, grant), now(role, changeset, grant)}

    %{
      "change" => change_name(changeset.action.type),
      "added" => maps |> Enum.map(fn {old, new} -> count_new(old, new) end) |> Enum.sum(),
      "removed" => maps |> Enum.map(fn {old, new} -> count_new(new, old) end) |> Enum.sum(),
      "write_types" => changed_types(write_before, write_now),
      "read_types" => changed_types(read_before, read_now),
      "widened" => Enum.any?(maps, fn {old, new} -> widened?(old, new) end)
    }
  end

  @doc """
  Whether going from the grant map `old` to `new` allows something `old` did
  not, on the role's own terms.

  A type with no entry is unrestricted, so losing its entry widens, and gaining
  one never does. Between two lists, an entry the old list did not cover
  widens: `custom_fields` covers every `custom_fields.<name>`, and
  `custom_fields.<group>` its `custom_fields.<group>.<sub>`
  (`KilnCMS.CMS.FieldAccess`).

  Each map is judged by itself, and the role by itself. A write grant also lets
  its holder read the field, so a read entry the write grant already implied
  counts as widening. A member's own grants, and the account's, decide with the
  role's (`KilnCMS.Accounts.Scoping`): `false` does not say that nobody gained
  anything, as a role's entry for a type takes the place of a narrower one on
  the account.
  """
  @spec widened?(map(), map()) :: boolean()
  def widened?(old, new) do
    Enum.any?(old, fn {type, held} ->
      case new do
        %{^type => entries} -> Enum.any?(entries, &(not covered?(&1, held)))
        _unrestricted -> true
      end
    end)
  end

  defp covered?(entry, held) do
    Enum.any?(held, fn grant ->
      entry == grant or String.starts_with?(entry, grant <> ".")
    end)
  end

  defp count_new(old, new) do
    Enum.sum_by(new, fn {type, entries} ->
      length(entries -- Map.get(old, type, []))
    end)
  end

  defp changed_types(old, new) do
    (Map.keys(old) ++ Map.keys(new))
    |> Enum.uniq()
    |> Enum.count(&(Map.fetch(old, &1) != Map.fetch(new, &1)))
  end

  defp change_name(:create), do: "created"
  defp change_name(:update), do: "updated"
  defp change_name(:destroy), do: "deleted"

  # An update's data is the row as it was read, which the `UPDATE` checks is
  # still so (`Accounts.Changes.GrantsUnchangedSinceRead`); a destroy's is
  # re-read under its lock.
  defp before(%{action: %{type: :create}}, _grant), do: %{}
  defp before(changeset, grant), do: grants(changeset.data, grant)

  defp now(_role, %{action: %{type: :destroy}}, _grant), do: %{}
  defp now(role, _changeset, grant), do: grants(role, grant)

  # Lists as sets: their order grants nothing. A stored value the shape
  # validation would refuse today (a non-list, a non-string entry) is read as
  # `Scoping` reads it, as no grant, so an old row can still be deleted.
  defp grants(role, grant) do
    case Map.get(role, grant) do
      %{} = grants when not is_struct(grants) ->
        for {type, entries} when is_list(entries) <- grants, into: %{} do
          {type, entries |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.sort()}
        end

      _none ->
        %{}
    end
  end
end
