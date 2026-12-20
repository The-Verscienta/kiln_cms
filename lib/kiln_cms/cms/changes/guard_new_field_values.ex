defmodule KilnCMS.CMS.Changes.GuardNewFieldValues do
  @moduledoc """
  Refuses a write that stores a first value under a custom field someone is
  renaming, reshaping or deleting at the same moment (#3875). The rules, the
  lock it takes and the lock order are `KilnCMS.CMS.FieldValueLock`'s.

  On every action that builds `custom_fields` (or a working copy's held map)
  in its changes, and declared after them. `:publish`, the transitions out of
  `:published` and `:restore_version` build theirs in a `before_action` and
  call `FieldValueLock` there instead.

  The hook goes first in line, before any that locks a row
  (`Changes.CheckExpectedVersion`): it may wait for a sync that is waiting for
  that row. Inside a transaction the caller opened (a release) earlier writes
  already hold rows, and so do the other records of a bulk write, so there it
  does not wait. An API update is a bulk write of one record, and waits, from
  the batch's own hook when that takes locks (`FieldValueLock.ahead/1`).
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.FieldValueLock

  @impl true
  def change(changeset, _opts, _context), do: guard(changeset, :wait)

  @impl true
  def batch_change([changeset], _opts, _context), do: [guard(changeset, :wait)]
  def batch_change(changesets, _opts, _context), do: Enum.map(changesets, &guard(&1, :try))

  defp guard(changeset, mode) do
    mode = if KilnCMS.Repo.in_transaction?(), do: :try, else: mode

    changeset
    |> FieldValueLock.mark(mode)
    |> Ash.Changeset.before_action(&FieldValueLock.guard_marked/1, prepend?: true)
  end
end
