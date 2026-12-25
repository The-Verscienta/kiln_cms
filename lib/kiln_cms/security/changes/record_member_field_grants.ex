defmodule KilnCMS.Security.Changes.RecordMemberFieldGrants do
  @moduledoc """
  The `:member_field_grants_changed` audit event (#4031) of one person's own
  per-field grants (`field_grants`, `field_read_grants`): those set on their
  membership of a site, or on their account. The custom role's twin is
  `KilnCMS.Security.Changes.RecordRoleFieldGrants` (#3800). Built on
  `KilnCMS.Security.Changes.Record`, in the transaction, so the event commits
  or rolls back with the grants.

  Declared on `OrgMembership`'s `:create`, `:update` and `:destroy` and on
  `User`'s `:manage_access`. Written only when a grant really changed: an edit
  of the role, the audiences or the type scopes, the same entries in another
  order, and a membership added or removed without field grants write nothing.
  Neither does a create that an upsert turned into a read of the row already
  there (as in `KilnCMS.Security.Changes.RecordAudienceChange`).

  A custom field rename moves the entry naming the field as a system write in
  SQL (`KilnCMS.CMS.Changes.RenameFieldReferences`), so it does not come
  through here. It changes no access and is not recorded.

  The target is the account (target type `user`). A membership's event lands in
  the log of its own site, whichever site the acting admin is viewing. An
  account's grants belong to no site: the event goes to the site the request
  ran in, else the default site, so a write from code is recorded too.

  Metadata, counts only, never a field, type or role name:

    * `change` - `"created"`, `"updated"` or `"deleted"`: what was done to the
      membership; always `"updated"` for an account;
    * `added` / `removed` / `write_types` / `read_types` - see
      `KilnCMS.Security.FieldGrantChange.counts/1`;
    * `level` - `"site"` (a membership) or `"platform"` (the account);
    * `widened` - whether the grants allow anything they did not before.

  ## `widened`

  For each content type the first of the membership, its custom role and the
  account to have an entry decides (`KilnCMS.Accounts.Scoping`). So an entry
  added to a membership can widen, by taking the place of a narrower one on the
  role, and one taken away may not. A membership's event therefore compares
  what the three resolve to, before and after. Both sides use the custom role
  the row ends up with: the event speaks of the grants, not of a role assigned
  in the same save, which is an event of its own
  (`KilnCMS.Security.Changes.RecordMemberCustomRole`).

  It compares grants and nothing else: not the tier or type scopes beside them,
  nor, for a new membership, what the person could do before they had one.

  An account's event judges the account's own maps alone: they decide on every
  site, beside a different membership and role on each. A removed membership's
  has no `widened`: the person loses the site.

  A removal counts the grants on the copy it was given, which another admin may
  have edited since it was read.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Security.Changes.Record
  alias KilnCMS.Security.FieldGrantChange
  alias KilnCMS.Security.Recorder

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

  defp type(record, changeset) do
    if inserted?(record, changeset) and
         record |> pairs(changeset) |> FieldGrantChange.changed?(),
       do: :member_field_grants_changed
  end

  # An upsert that met the row already there returns that row: nothing was
  # inserted, so nothing changed.
  defp inserted?(record, %{action: %{type: :create}} = changeset),
    do: Ash.Changeset.get_attribute(changeset, :id) == record.id

  defp inserted?(_record, _changeset), do: true

  defp metadata(record, changeset) do
    pairs = pairs(record, changeset)

    pairs
    |> FieldGrantChange.counts()
    |> Map.merge(%{
      "change" => change_name(changeset.action.type),
      "level" => level(record),
      # nil is left out by the sanitizer.
      "widened" => widened?(record, changeset, pairs)
    })
  end

  defp widened?(_record, %{action: %{type: :destroy}}, _pairs), do: nil

  defp widened?(%OrgMembership{} = membership, _changeset, pairs) do
    under = [account(membership.user_id), role(membership.role_id)]

    FieldGrantChange.attributes()
    |> Enum.zip(pairs)
    |> Enum.any?(fn {grant, {old, new}} ->
      base =
        Enum.reduce(under, %{}, &Map.merge(&2, FieldGrantChange.grants(&1, grant)))

      FieldGrantChange.widened?(Map.merge(base, old), Map.merge(base, new))
    end)
  end

  defp widened?(_user, _changeset, pairs),
    do: Enum.any?(pairs, fn {old, new} -> FieldGrantChange.widened?(old, new) end)

  # Two system reads of what the write itself resolves to, for one boolean;
  # nothing read leaves this change. A failed read raises, and the write rolls
  # back with it: the event is not written half-judged.
  defp account(user_id) do
    # authorize?: false — judges the write's own event; nothing read is returned
    Accounts.get_user!(user_id, authorize?: false, not_found_error?: false)
  end

  defp role(nil), do: nil

  defp role(id) do
    # authorize?: false — judges the write's own event; nothing read is returned
    Accounts.get_role!(id, authorize?: false, not_found_error?: false)
  end

  defp change_name(:create), do: "created"
  defp change_name(:update), do: "updated"
  defp change_name(:destroy), do: "deleted"

  defp pairs(record, changeset) do
    for grant <- FieldGrantChange.attributes(), do: pair(record, changeset, grant)
  end

  defp pair(record, %{action: %{type: :create}}, grant),
    do: {%{}, FieldGrantChange.grants(record, grant)}

  defp pair(record, %{action: %{type: :destroy}}, grant),
    do: {FieldGrantChange.grants(record, grant), %{}}

  # A map the write leaves alone did not change, whatever the caller loaded.
  defp pair(record, changeset, grant) do
    now = FieldGrantChange.grants(record, grant)

    if Ash.Changeset.changing_attribute?(changeset, grant),
      do: {FieldGrantChange.grants(changeset.data, grant), now},
      else: {now, now}
  end

  defp level(%OrgMembership{}), do: "site"
  defp level(_user), do: "platform"

  defp tenant(%OrgMembership{organization_id: org_id}, _changeset), do: org_id

  # An account has no site of its own, and a write from code names none: with
  # no tenant the recorder would skip the event without a word. `org_id/1`
  # answers the default site for none.
  defp tenant(_user, changeset) do
    Accounts.org_id(changeset.tenant || changeset.context[Recorder.tenant_key()])
  end

  defp user_id(%OrgMembership{user_id: user_id}), do: user_id
  defp user_id(%{id: id}), do: id
end
