defmodule KilnCMS.CMS.Changes.DiscardPendingAdminAllowlist do
  @moduledoc """
  The body of `SiteAdminAllowlist`'s `:discard_pending` (#2494): drop a
  pending list and keep the active one. Idempotent: with nothing pending (or
  a list that has lapsed) it clears the columns and records nothing.

  Discarding a live pending list is a person's decision about the list, so it
  records `admin_allowlist_changed` in the transaction with `state:
  "discarded"` and the counts of the list it dropped against the active one
  (`RecordAdminAllowlistChange.describe/4`). Any org admin may discard: the
  action's policy is the settings write policy.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS.Changes.RecordAdminAllowlistChange
  alias KilnCMS.CMS.SiteAdminAllowlist
  alias KilnCMS.Security.Changes.Record

  @dropped :admin_allowlist_discarded

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> Ash.Changeset.before_action(&discard/1)
    |> Record.change(
      [
        type: :admin_allowlist_changed,
        when: fn _record, changeset ->
          match?(%User{}, changeset.context[:private][:actor]) and
            is_map(changeset.context[@dropped])
        end,
        target: fn record, _changeset -> {"site_admin_allowlist", record.id} end,
        metadata: fn record, changeset ->
          dropped = changeset.context[@dropped]

          RecordAdminAllowlistChange.describe(
            "discarded",
            record.cidrs || [],
            dropped.cidrs,
            dropped.restrict_sign_in
          )
        end
      ],
      context
    )
  end

  # `changeset.data` is the row as `get_and_lock_for_update` re-read it.
  defp discard(changeset) do
    changeset
    |> Ash.Changeset.force_change_attributes(%{
      pending_cidrs: nil,
      pending_restrict_sign_in: nil,
      pending_at: nil
    })
    |> Ash.Changeset.set_context(%{@dropped => SiteAdminAllowlist.pending(changeset.data)})
  end
end
