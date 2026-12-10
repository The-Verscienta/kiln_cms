defmodule KilnCMS.CMS.Changes.RecordFormerName do
  @moduledoc """
  Writes a field's old name into its `former_names` ledger when an update
  renames it (#3371).

  `Changes.SyncFieldValues` moves the stored values of a renamed field to the
  new key on every record, but versions are hash-chained (#671) and keep the
  key the field had when they were saved. The ledger is what lets a restore
  (`KilnCMS.CMS.FormerNames`) put such a value back under the current name
  instead of dropping it as undeclared.

  The ledger is most recent first. A rename back to a former name takes that
  name off the list, as the field is called that again. It keeps at most
  `max_entries/0` names: a field renamed more often than that forgets the
  oldest, and a restore from before those renames drops its value, as every
  restore did before the ledger existed.
  """
  use Ash.Resource.Change

  @max_entries 50

  @doc "How many former names a field keeps."
  @spec max_entries() :: pos_integer()
  def max_entries, do: @max_entries

  @impl true
  def change(changeset, _opts, _context) do
    from = changeset.data.name
    to = Ash.Changeset.get_attribute(changeset, :name)

    if is_binary(from) and is_binary(to) and from != to do
      ledger =
        [from | changeset.data.former_names || []]
        |> Enum.reject(&(&1 == to))
        |> Enum.uniq()
        |> Enum.take(@max_entries)

      Ash.Changeset.force_change_attribute(changeset, :former_names, ledger)
    else
      changeset
    end
  end
end
