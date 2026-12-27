defmodule KilnCMS.Security.Changes.RecordCustomRoleDeletion do
  @moduledoc """
  One `:member_custom_role_changed` audit event (#4042) for each member who held
  a custom role that is being deleted. The database takes the role off their
  memberships (the foreign key is `on_delete: :nilify`), so no membership action
  runs that could record it. `KilnCMS.Security.Changes.RecordMemberCustomRole`
  covers every other way a member's custom role changes, and documents the
  event.

  Declared on `Accounts.Role`'s `:destroy`, after `get_and_lock_for_update()`:
  with the role's row locked nobody else can be given it, and the members are
  then read under their own locks, so one whose role another transaction just
  changed is not counted. In id order, as every path that locks several
  memberships takes them.

  In the transaction: an event that can't be written rolls the deletion back.
  Each event has `change` `"removed"`, `via` `"role_deleted"` and the deleted
  role's id as `previous_role_id`, and lands in the log of the membership's site.

  An erased account keeps its membership row and the role on it, so it is a
  holder too. Its event has **no target**: erasure took the account's id out of
  the log, and nothing would take this one out again.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.Security.Changes.RecordMemberCustomRole
  alias KilnCMS.Security.Recorder

  @holders_key :kiln_custom_role_holders

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      Ash.Changeset.put_context(changeset, @holders_key, holders(changeset.data.id))
    end)
    |> Ash.Changeset.after_action(fn changeset, role ->
      record_all(changeset.context[@holders_key], role, changeset, user(context.actor))
    end)
  end

  defp holders(role_id) do
    query =
      Accounts.OrgMembership
      |> Ash.Query.filter(role_id == ^role_id)
      |> Ash.Query.select([:id, :user_id, :organization_id])
      |> Ash.Query.load(user: Ash.Query.select(User, [:id, :anonymized_at]))
      |> Ash.Query.sort(id: :asc)
      |> Ash.Query.lock(:for_update)

    # authorize?: false — every holder loses the role, so each needs its event;
    # nothing read is returned
    Accounts.list_org_memberships!(authorize?: false, query: query)
  end

  defp record_all(holders, role, changeset, user) do
    Enum.reduce_while(holders, {:ok, role}, fn membership, ok ->
      {target_type, target_id} = target(membership)

      case Recorder.record(:member_custom_role_changed,
             tenant: membership.organization_id,
             user: user,
             target_type: target_type,
             target_id: target_id,
             metadata: RecordMemberCustomRole.metadata(role.id, nil, "role_deleted"),
             request: changeset.context[Recorder.context_key()]
           ) do
        {:error, error} -> {:halt, {:error, error}}
        _ok_or_skipped -> {:cont, ok}
      end
    end)
  end

  defp target(%{user: %User{anonymized_at: nil}, user_id: id}), do: {"user", id}
  defp target(_erased), do: {nil, nil}

  defp user(%User{} = user), do: user
  defp user(_other), do: nil
end
