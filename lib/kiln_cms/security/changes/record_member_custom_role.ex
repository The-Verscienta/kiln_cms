defmodule KilnCMS.Security.Changes.RecordMemberCustomRole do
  @moduledoc """
  The `:member_custom_role_changed` audit event (#4042) of a membership whose
  custom role (`OrgMembership.role_id`) changed: a custom role carries type
  scopes and field grants, so another one changes what the member may read and
  edit. Built on `KilnCMS.Security.Changes.Record`, in the transaction, so the
  event commits or rolls back with the role.

  Declared on every `OrgMembership` action that can write `role_id`: `:create`,
  `:update`, `:destroy`, `:approve_registration_by_invitation` and
  `:raise_role_by_invitation`. Deleting the custom role itself clears it from
  its members with no action of theirs:
  `KilnCMS.Security.Changes.RecordCustomRoleDeletion` records that.

  Written only when the custom role really changed: an edit that leaves it
  alone, a membership added or removed without one, and a create that an upsert
  turned into a read of the row already there write nothing.

  The target is the account (target type `user`), and the event lands in the
  log of the membership's own site, whichever site the acting admin is viewing.
  Declare it last: it locks the membership's row, which comes after the
  account's and the invitation's (`KilnCMS.Accounts.AccountLock`).

  Metadata, ids only, never a role's name:

    * `change` - `"assigned"` (the member had none), `"changed"` (another one)
      or `"removed"` (none now);
    * `role_id` / `previous_role_id` - the custom role held after and before,
      each absent when there was none;
    * `via` - `"membership_removed"` when the membership was removed, or
      `"role_deleted"` when the role was; absent otherwise.

  The previous role is read from the row as it stands, under its lock, rather
  than from the copy the caller loaded: another admin may have changed it since.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias KilnCMS.Accounts
  alias KilnCMS.Security.Changes.Record

  @previous_key :kiln_previous_custom_role_id

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> Ash.Changeset.before_action(&note_previous/1)
    |> Record.change(
      [
        type: &type/2,
        tenant: fn membership, _changeset -> membership.organization_id end,
        target: fn membership, _changeset -> {"user", membership.user_id} end,
        metadata: fn membership, changeset ->
          metadata(previous(changeset), current(membership, changeset), via(changeset))
        end
      ],
      context
    )
  end

  @doc """
  The event's metadata for a member's custom role going from `previous` to
  `current` (role ids, or `nil` for none).
  """
  @spec metadata(Ash.UUID.t() | nil, Ash.UUID.t() | nil, String.t() | nil) :: map()
  def metadata(previous, current, via) do
    # nil values are left out by the sanitizer.
    %{
      "change" => change_name(previous, current),
      "role_id" => current,
      "previous_role_id" => previous,
      "via" => via
    }
  end

  defp change_name(nil, _current), do: "assigned"
  defp change_name(_previous, nil), do: "removed"
  defp change_name(_previous, _current), do: "changed"

  defp type(membership, changeset) do
    if touched?(membership, changeset) and
         previous(changeset) != current(membership, changeset),
       do: :member_custom_role_changed
  end

  # An upsert that met the row already there returns that row: nothing was
  # inserted, so nothing changed.
  defp touched?(membership, %{action: %{type: :create}} = changeset),
    do: Ash.Changeset.get_attribute(changeset, :id) == membership.id

  # A role the write leaves alone did not change, whatever the caller loaded.
  defp touched?(_membership, changeset), do: writes_role?(changeset)

  defp writes_role?(%{action: %{type: :destroy}}), do: true
  defp writes_role?(changeset), do: Ash.Changeset.changing_attribute?(changeset, :role_id)

  defp note_previous(%{action: %{type: :create}} = changeset), do: changeset

  defp note_previous(changeset) do
    if writes_role?(changeset),
      do: Ash.Changeset.put_context(changeset, @previous_key, stored_role_id(changeset.data.id)),
      else: changeset
  end

  # The lock keeps the answer true until the write. A row that is gone answers
  # nil, and the write itself then fails as stale.
  defp stored_role_id(membership_id) do
    query =
      Accounts.OrgMembership
      |> Ash.Query.filter(id == ^membership_id)
      |> Ash.Query.select([:id, :role_id])
      |> Ash.Query.lock(:for_update)

    # authorize?: false — reads the row this write is authorized to change, for its own event
    case Accounts.list_org_memberships!(authorize?: false, query: query) do
      [%{role_id: role_id}] -> role_id
      [] -> nil
    end
  end

  defp previous(changeset), do: changeset.context[@previous_key]

  defp current(_membership, %{action: %{type: :destroy}}), do: nil
  defp current(membership, _changeset), do: membership.role_id

  defp via(%{action: %{type: :destroy}}), do: "membership_removed"
  defp via(_changeset), do: nil
end
