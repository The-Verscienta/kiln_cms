defmodule KilnCMS.CMS.Changes.SameStripAttempt do
  @moduledoc """
  Limits a write about a held upload's metadata strip (#3990) to a row that is
  still held and whose last attempt is the one the caller read.

  The comparison is part of the `UPDATE`: an upload released since the read,
  or tried again, is a `StaleRecord`, so a run changes only its own count.
  """
  use Ash.Resource.Change

  require Ash.Expr

  @impl true
  def change(changeset, _opts, _context) do
    attempted_at = changeset.data.derive_attempted_at

    Ash.Changeset.filter(
      changeset,
      Ash.Expr.expr(
        quarantined == true and is_not_distinct_from(derive_attempted_at, ^attempted_at)
      )
    )
  end
end
