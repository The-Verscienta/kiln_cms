defmodule KilnCMS.Accounts.Changes.GrantsUnchangedSinceRead do
  @moduledoc """
  A compare-and-swap on the per-field grants of a role or a membership
  (`field_grants`, `field_read_grants`): the `UPDATE` matches only a row whose
  stored maps are still the ones the caller read (#3902).

  A custom field rename moves the grants naming the field, in SQL and without
  touching `updated_at` (`KilnCMS.CMS.Changes.RenameFieldReferences`). A team
  form opened before it still holds the old key, and saving that form would
  write the key back: the editors it grants the field to would lose it, or be
  given a field created later under the old name. Comparing the maps
  themselves catches that, and another admin's edit of the same grants.

  A miss raises `Ash.Error.Changes.StaleRecord`: read the row again. The
  filter is part of the `UPDATE`, so it takes no lock of its own. A map the
  caller did not load is not compared.
  """
  use Ash.Resource.Change

  import Ash.Expr

  @grants [:field_grants, :field_read_grants]

  @impl true
  def change(changeset, _opts, _context) do
    Enum.reduce(@grants, changeset, fn grant, changeset ->
      case Map.get(changeset.data, grant) do
        %Ash.NotLoaded{} -> changeset
        nil -> Ash.Changeset.filter(changeset, expr(is_nil(^ref(grant))))
        %{} = read -> Ash.Changeset.filter(changeset, expr(^ref(grant) == ^read))
      end
    end)
  end
end
