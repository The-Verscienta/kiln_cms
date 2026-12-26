defmodule KilnCMS.CMS.Changes.StateUnchangedSinceRead do
  @moduledoc """
  A compare-and-swap on `state`: the `UPDATE` matches only a row still in the
  workflow state of the struct the caller holds (#2532).

  `optimistic_lock(:lock_version)` does not cover this on its own, because
  the workflow writes keep `lock_version`: `:publish`, `:publish_scheduled`,
  `:unpublish` and `:unpublish_scheduled` (which fold a working copy into the
  live columns), `:archive` and `:unarchive`. A struct held across one of
  them still passes the lock while its `state` and text no longer describe
  the row. Two actions pair the two, as `If-Match` pairs
  `{lock_version, state}` (`KilnCMS.CMS.Changes.CheckExpectedVersion`):

    * `:update`, because its policies judge the struct: whether a change to
      `unpublish_at` or `expiry_action` needs the publish permission
      (`KilnCMS.CMS.Checks.LiveOrScheduled`). So do its publish gates and the
      changes that re-fire and announce an edit to a live page.
    * `:restore_version`, because `RestoreVersion` judges the struct: its state
      picks the claim and alt-text gates and its values decide which
      force-changes Ash drops.

  The filter is part of the `UPDATE` itself, so it takes no lock of its own and
  holds for a bulk update as for a single one. A caller that keeps a record
  across a workflow write has to use the one that write returned, or read it
  again.

  A miss raises `Ash.Error.Changes.StaleRecord`, the same error as the lock.
  """
  use Ash.Resource.Change

  require Ash.Expr

  @impl true
  def change(changeset, _opts, _context) do
    case changeset.data.state do
      # A state a newer release wrote (#3508) can't be a filter value: the
      # column refuses it as input. "Still none this release knows" is the
      # same compare-and-swap.
      %KilnCMS.Types.UnknownAtom{} ->
        known = KilnCMS.CMS.Content.states()
        Ash.Changeset.filter(changeset, Ash.Expr.expr(state not in ^known))

      read ->
        Ash.Changeset.filter(changeset, Ash.Expr.expr(state == ^read))
    end
  end
end
