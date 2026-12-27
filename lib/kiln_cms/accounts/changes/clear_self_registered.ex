defmodule KilnCMS.Accounts.Changes.ClearSelfRegistered do
  @moduledoc """
  On `KilnCMS.Accounts.OrgMembership`'s `:update`: an edit that changes the
  tier, the custom role, a type scope or a field grant ends the row's
  `self_registered` (ADR 0118). An admin has decided about this person, so a
  site admin's invitation no longer raises them
  (`Changes.RaiseRoleByInvitation`).

  An edit of the audiences alone keeps it: billing writes those through this
  action too, and paying is not an admin's decision about the tier.
  """
  use Ash.Resource.Change

  @decisions [
    :role,
    :role_id,
    :editable_types,
    :readable_types,
    :field_grants,
    :field_read_grants
  ]

  @impl true
  def change(changeset, _opts, _context) do
    if Enum.any?(@decisions, &Ash.Changeset.changing_attribute?(changeset, &1)),
      do: Ash.Changeset.force_change_attribute(changeset, :self_registered, false),
      else: changeset
  end
end
