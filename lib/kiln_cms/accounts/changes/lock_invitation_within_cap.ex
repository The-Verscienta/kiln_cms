defmodule KilnCMS.Accounts.Changes.LockInvitationWithinCap do
  @moduledoc """
  The site-admin cap of `KilnCMS.Accounts.Checks.SiteAdminOfInvitationOrg`,
  asked again of the stored row, on `Invitation`'s `:resend` and `:revoke`.

  The policy judges the struct the caller passed, and a caller may pass one
  it loaded a while ago: the Registrations page holds the rows it read at
  mount. Meanwhile a platform admin may have re-invited the same address at
  `:admin`, which resends the same row. Judged on the stale `:editor` struct,
  a site admin would then re-mail or delete an admin invitation.

  So, in a `before_action` hook, the row is re-read and locked
  `FOR UPDATE` (`get_and_lock_for_update/0`, which becomes the changeset's
  data, so the audit event records the row's real role), and an actor that
  `KilnCMS.Accounts.Checks.PlatformAdmin` does not admit is refused the
  policy's `Forbidden` when the locked row is `:admin` or carries a custom
  role. The policy still checks the values the call would write.

  A call with authorization off is left alone: it has no cap to enforce.
  """
  use Ash.Resource.Change

  alias Ash.Resource.Change.GetAndLockForUpdate
  alias KilnCMS.Accounts.Checks.PlatformAdmin
  alias KilnCMS.Accounts.Checks.SiteAdminOfInvitationOrg

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> GetAndLockForUpdate.change([], context)
    |> Ash.Changeset.before_action(&guard(&1, context))
  end

  @impl true
  def atomic(_changeset, _opts, _context),
    do: {:not_atomic, "the cap is judged on the row locked for update"}

  defp guard(%{valid?: false} = changeset, _context), do: changeset

  defp guard(changeset, context) do
    if context.authorize? and not platform_admin?(changeset, context) and
         not SiteAdminOfInvitationOrg.below_admin?(changeset.data.role, changeset.data.role_id),
       do: Ash.Changeset.add_error(changeset, forbidden(changeset, context)),
       else: changeset
  end

  # The bypass's own question, with the context it would have asked it in.
  defp platform_admin?(changeset, context),
    do:
      PlatformAdmin.match?(
        context.actor,
        %{resource: changeset.resource, action: changeset.action, subject: changeset},
        []
      )

  defp forbidden(changeset, context),
    do:
      Ash.Error.Forbidden.Policy.exception(
        resource: changeset.resource,
        action: changeset.action,
        actor: context.actor
      )
end
