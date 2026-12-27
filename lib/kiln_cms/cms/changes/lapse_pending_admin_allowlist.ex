defmodule KilnCMS.CMS.Changes.LapsePendingAdminAllowlist do
  @moduledoc """
  The body of `SiteAdminAllowlist`'s `:lapse_pending` (#3941): clear a pending
  list nobody confirmed within its 10 minutes, and record that it lapsed. Run
  by `KilnCMS.Security.AdminAllowlistLapseWorker`.

  The event is `admin_allowlist_changed` with `state: "lapsed"` and the counts
  of the list that lapsed against the active one. It names no person and no
  address: running out of time is nobody's act, and the person whose later
  save finds the list did not cause it.

  ## Recorded once

  The row that holds a lapsed list is what says it is still to be recorded, so
  the event and the clearing of the columns are one transaction, on the locked
  row. A second sweep finds the columns empty and does nothing. The other
  writes that clear them (a save, a discard, the operator's override) call
  `record/3` with the row they locked, for the list the sweep had not reached.

  A list that can still be confirmed is left alone.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.Changes.RecordAdminAllowlistChange
  alias KilnCMS.CMS.SiteAdminAllowlist
  alias KilnCMS.Security.Recorder

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      now = DateTime.utc_now()

      # `changeset.data` is the row as `get_and_lock_for_update` re-read it.
      if SiteAdminAllowlist.lapsed(changeset.data, now) do
        changeset
        |> Ash.Changeset.force_change_attributes(SiteAdminAllowlist.no_pending())
        |> record(changeset.data, now)
      else
        changeset
      end
    end)
  end

  @doc """
  Records the lapse of the pending list in `row`, if it holds one, for a write
  that clears it, as of `now`. Call it from a `before_action` with the row the
  action locked: the event is written in the action's transaction, and one that cannot
  be written fails the action.
  """
  @spec record(Ash.Changeset.t(), struct() | nil, DateTime.t()) :: Ash.Changeset.t()
  def record(changeset, row, now \\ DateTime.utc_now()) do
    with %{} = lapsed <- SiteAdminAllowlist.lapsed(row, now),
         {:error, error} <-
           Recorder.record(:admin_allowlist_changed,
             tenant: row.org_id,
             target_type: "site_admin_allowlist",
             target_id: row.id,
             metadata:
               RecordAdminAllowlistChange.describe(
                 "lapsed",
                 row.cidrs || [],
                 lapsed.cidrs,
                 lapsed.restrict_sign_in
               )
           ) do
      Ash.Changeset.add_error(changeset, error)
    else
      _nothing_lapsed_or_recorded -> changeset
    end
  end
end
