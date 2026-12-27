defmodule KilnCMS.Security.Changes.RecordRoleChange do
  @moduledoc """
  The audit events (#2241) of a role change, for the actions that write one:
  `User.:manage_access`, and `OrgMembership`'s `:create`, `:update`,
  `:destroy` and `:raise_role_by_invitation` (#2452, always a raise). Built on `KilnCMS.Security.Changes.Record`, in the transaction,
  so the event commits or rolls back with the role.

    * a membership created, or a role raised: `:role_granted` (`role`, and
      `previous_role` when there was one). A create that an upsert turned
      into a read of the row already there (the billing recompute and the
      legacy carry insert with `upsert_fields: []`) granted nothing, so it
      writes nothing: the returned row's id is not the one the insert
      generated (as in `KilnCMS.Security.Changes.RecordAudienceChange`);
    * a role lowered, or a membership removed: `:role_revoked` (`role` is the
      role that was taken away);
    * an edit that leaves the role as it was (audiences, type scopes): nothing.

  The target is the user whose role changed. A user's standing role is global,
  so it is recorded in the org the request ran in (the Ash context's
  `KilnCMS.Security.Recorder.tenant_key/0`); a membership names its own org, so
  the event lands in that org's log whichever org the acting admin is viewing.
  Erasure writes none of these: it forces `role` through `:anonymize`, a
  different action, clears the account's own grant through
  `:expire_role_grant`, and demotes its memberships through
  `OrgMembership.:erase` (#2774), which does not declare this change.

  Metadata the security alerts read (#2245):

    * `level` — `"site"` for a membership, `"platform"` for the account's own
      role;
    * `change` on `:role_revoked` — `"removed"` (membership deleted) or
      `"demoted"` (role lowered);
    * `via` on `:role_granted` — `"legacy_carry"` when the write is
      `KilnCMS.Accounts.LegacyAffiliation` copying a legacy account's standing
      role onto its first membership (Ash context `kiln_legacy_carry: true`),
      which grants nothing the account did not already hold.

  A removed membership records the role it **effectively** held (`role` is
  `RoleGrant.effective_role/1`): removing a member whose admin power comes
  from a live temporary grant takes admin away, and the event says so.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.RoleGrant
  alias KilnCMS.Security.Changes.Record

  @impl true
  def change(changeset, _opts, context) do
    Record.change(
      changeset,
      [
        type: &type/2,
        tenant: &tenant/2,
        target: fn record, _changeset -> {"user", user_id(record)} end,
        metadata: &metadata/2
      ],
      context
    )
  end

  defp type(record, %{action: %{type: :create}} = changeset) do
    if inserted?(record, changeset), do: with_role(record, :role_granted)
  end

  defp type(record, %{action: %{type: :destroy}}), do: with_role(record, :role_revoked)

  defp type(record, changeset) do
    previous = changeset.data.role

    cond do
      previous == record.role -> nil
      granted?(record.role, previous) -> :role_granted
      true -> :role_revoked
    end
  end

  # An elevation, or a tier written over a role this release does not know
  # (#3508): that one was no tier here, so the tier is new. `elevation?/2`
  # alone would call it a demotion, and a new admin would raise no alert.
  # `:viewer` over one is still a demotion (the removal of a last membership
  # writes it).
  defp granted?(role, previous) do
    RoleGrant.elevation?(role, previous) or
      (role in [:editor, :admin] and is_struct(previous, KilnCMS.Types.UnknownAtom))
  end

  # An upsert that met the row already there returns that row: nothing was
  # inserted, so nothing was granted.
  defp inserted?(record, changeset),
    do: Ash.Changeset.get_attribute(changeset, :id) == record.id

  defp with_role(%{role: role}, type) when not is_nil(role), do: type
  defp with_role(_record, _type), do: nil

  defp metadata(record, changeset),
    do: record |> role_metadata(changeset) |> Map.put("level", level(record))

  defp role_metadata(record, %{action: %{type: :update}} = changeset) do
    if granted?(record.role, changeset.data.role),
      do: via(%{"role" => record.role, "previous_role" => changeset.data.role}, changeset),
      else: %{"role" => changeset.data.role, "change" => "demoted"}
  end

  defp role_metadata(record, %{action: %{type: :destroy}}),
    do: %{"role" => RoleGrant.effective_role(record), "change" => "removed"}

  defp role_metadata(record, changeset), do: via(%{"role" => record.role}, changeset)

  defp via(metadata, changeset) do
    if changeset.context[:kiln_legacy_carry] == true,
      do: Map.put(metadata, "via", "legacy_carry"),
      else: metadata
  end

  defp level(%OrgMembership{}), do: "site"
  defp level(_user), do: "platform"

  defp tenant(%OrgMembership{organization_id: org_id}, _changeset), do: org_id
  defp tenant(_user, _changeset), do: nil

  defp user_id(%OrgMembership{user_id: user_id}), do: user_id
  defp user_id(%{id: id}), do: id
end
