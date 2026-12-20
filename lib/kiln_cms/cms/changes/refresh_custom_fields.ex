defmodule KilnCMS.CMS.Changes.RefreshCustomFields do
  @moduledoc """
  Publishes the custom fields the **row** holds, not the ones the caller's
  struct was loaded with (#3876).

  `:publish` and `:publish_scheduled` take no optimistic lock: a routine
  concurrent edit must not refuse a publish. But they re-derive the computed
  fields, and that writes the whole `custom_fields` map, built from
  `changeset.data`. When a field was renamed, reshaped or deleted since that
  struct was loaded (`Changes.SyncFieldValues`), the map written back is the
  old one over the rewritten one, and the renamed value is lost; and
  `Validations.RequiredCustomFields` judges the old map against the new
  definitions.

  So, in a `before_action`:

    1. lock the row (`FOR NO KEY UPDATE`), waiting for a value sync that holds
       it, or another writer, but not for the foreign key check of a child page
       being filed under it;
    2. put the row's own `custom_fields` on `changeset.data`;
    3. only then read the definitions again, in a later statement, which sees
       everything that committed before the lock was granted;
    4. re-derive the computed fields from the two
       (`ApplyCustomFields.refresh_from_row/2`). A first value for a field that
       is being changed right now is left out (`FieldValueLock.settle/1`).

  It never refuses: a publish has to happen. A row that is gone (or in the
  trash) is left to the action's own filters, and an `expected_lock_version`
  still refuses through `Changes.CheckExpectedVersion`.

  Declared before every gate that reads the custom fields, and after
  `Changes.CheckpointCollabRoom`, so a formula over the body reads the prose
  being published. The retiring transitions do the same inside
  `Changes.FoldWorkingCopy`, which locks the row anyway.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias KilnCMS.CMS.Changes.ApplyCustomFields
  alias KilnCMS.CMS.FieldValueLock

  @impl true
  def change(changeset, _opts, _context),
    do: Ash.Changeset.before_action(changeset, &refresh/1)

  defp refresh(%{resource: resource, data: %{id: id, org_id: org_id}} = changeset) do
    # authorize?: false — as `Changes.FoldWorkingCopy`'s read of the same row:
    # the caller was already authorized for this very write, one column of it
    # is read back under a lock, and nothing read leaves the changeset. The
    # caller is often the AshOban scheduler, which has no read grant.
    resource
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:custom_fields])
    |> Ash.Query.lock("FOR NO KEY UPDATE")
    |> Ash.read_one(authorize?: false, tenant: org_id)
    |> case do
      {:ok, nil} -> changeset
      {:ok, row} -> refresh_from(changeset, row)
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  defp refresh_from(changeset, row) do
    changeset
    |> ApplyCustomFields.refresh_from_row(row.custom_fields)
    |> FieldValueLock.settle()
  end
end
