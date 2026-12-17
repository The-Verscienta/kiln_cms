defmodule KilnCMS.CMS.EditorialReadScope do
  @moduledoc """
  Who reads what hangs off content **by type**: comment threads and tasks.

  `KilnCMS.CMS.Comment` and `KilnCMS.CMS.Task` point at their content softly
  (`content_type` + `content_id`), so the content's own read policy never
  sees them. This is the rule they follow instead, the editorial read scope
  (`readable_types`) applied to the stored type name:

    * an **admin** (effective tier on the org) reads every type;
    * an **editor** reads a type whose scope group is in their
      `readable_types` scope, or in an explicit `editable_types` entry
      (`KilnCMS.Accounts.Scoping.editorial_read_groups/2`); an empty
      `readable_types` scope is unrestricted;
    * anyone else (a viewer, a foreign org, a membership not yet approved, an
      erased account, no actor) reads none.

  It is decided by **type**, not by document state: a published document of
  an out-of-scope type is readable as content, but its discussion and tasks
  are editorial work and stay out of reach.

  A stored name maps to its scope group through
  `KilnCMS.CMS.ContentTypes.scope_group_for_stored_name/2`: a compiled type
  is its own group, an admin-defined type (archived or not) is `"entry"`, and
  a name that names no type on the org has no group, which only an
  unrestricted scope admits.

  Three shapes of the same decision:

    * `allowed/2` for a policy filter over many rows
      (`KilnCMS.CMS.Checks.EditorialAnchorReadable`);
    * `reader?/3` for one account and one type (mail at send time, the
      assignee validation);
    * `readers/3` and `readers/5` for a roster of accounts and one type,
      without one membership read per account (the mention roster, the
      assignee picker).
  """

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.ContentTypes

  @typedoc "What the actor may read, as `allowed/2` answers it."
  @type allowed :: :all | :none | {:only, [String.t()]}

  @doc """
  The stored type names `actor` reads comments and tasks on, on the org
  `subject` runs under: `:all`, `:none` or `{:only, names}`.

  `subject` takes what `KilnCMS.Accounts.Scoping.effective_tier/2` takes (a
  query, a changeset, an org id, an `%Organization{}`, nil for the default
  org).
  """
  @spec allowed(map() | nil, term()) :: allowed()
  def allowed(actor, subject) do
    case Scoping.effective_tier(actor, subject) do
      :admin -> :all
      :editor -> editor_allowed(actor, subject)
      _none -> :none
    end
  end

  defp editor_allowed(actor, subject) do
    case Scoping.editorial_read_groups(actor, subject) do
      :all ->
        :all

      [] ->
        :none

      groups ->
        case ContentTypes.stored_names_in_groups(groups, Scoping.subject_org_id(subject)) do
          [] -> :none
          names -> {:only, names}
        end
    end
  end

  @doc """
  Whether `user` reads comments and tasks on `stored_type_name` on `org`.

  `org` takes what `allowed/2`'s `subject` does.
  """
  @spec reader?(map() | nil, term(), String.t() | nil) :: boolean()
  def reader?(user, org, stored_type_name) do
    case Scoping.effective_tier(user, org) do
      :admin ->
        true

      :editor ->
        case Scoping.editorial_read_groups(user, org) do
          :all -> true
          groups -> covers?(groups, group(stored_type_name, Scoping.subject_org_id(org)))
        end

      _none ->
        false
    end
  end

  @doc """
  `users` less those who are not a `reader?/3` of `stored_type_name` on
  `org`, reading their memberships once for all of them (two reads in all,
  both limited to these accounts). Order is kept.
  """
  @spec readers([map()], term(), String.t() | nil) :: [map()]
  def readers([], _org, _stored_type_name), do: []

  def readers(users, org, stored_type_name) do
    org_id = Accounts.org_id(org)
    {memberships, scoped_ids} = memberships(Enum.map(users, & &1.id), org_id)
    readers(users, org_id, stored_type_name, memberships, scoped_ids)
  end

  @doc """
  What `readers/5` decides from, for the accounts `user_ids` on `org`: their
  `:active` memberships there by user id (`custom_role` loaded), and the ids
  of those holding a membership row anywhere, in any status. Two reads, both
  limited to these accounts; read once and pass to `readers/5` to decide many
  types or many accounts.
  """
  @spec memberships([String.t()], term()) :: {%{String.t() => map()}, MapSet.t()}
  def memberships(user_ids, org) do
    org_id = Accounts.org_id(org)
    user_ids = Enum.reject(user_ids, &is_nil/1)

    # authorize?: false — `OrgMembership`'s read policy is self-only, and
    # this is the tier and scope resolution itself (as `Scoping`'s own lookup
    # is), for accounts other than the caller.
    memberships =
      org_id
      |> Accounts.list_memberships_for_org!(
        authorize?: false,
        query: [filter: [user_id: [in: user_ids]]],
        load: [:custom_role]
      )
      |> Map.new(&{&1.user_id, &1})

    # authorize?: false — the same resolution: which of these accounts hold a
    # membership row anywhere, which decides whether a legacy tier applies.
    scoped_ids =
      Accounts.list_org_memberships!(
        authorize?: false,
        query: [filter: [user_id: [in: user_ids]], select: [:id, :user_id]]
      )
      |> MapSet.new(& &1.user_id)

    {memberships, scoped_ids}
  end

  @doc """
  `readers/3` from memberships the caller has already read:
  `memberships_by_user` maps a user id to that account's `:active` membership
  on `org` (with `custom_role` loaded), and `scoped_ids` holds every account
  with a membership row anywhere, in any status. An account in neither is a
  membership-less (legacy) account.

  Raises when a membership's `custom_role` is not loaded, rather than reading
  it as "no role".
  """
  @spec readers([map()], term(), String.t() | nil, %{String.t() => map()}, MapSet.t()) ::
          [map()]
  def readers(users, org, stored_type_name, memberships_by_user, scoped_ids) do
    org_id = Accounts.org_id(org)
    group = group(stored_type_name, org_id)

    Enum.filter(users, fn user ->
      affiliation = affiliation(user.id, memberships_by_user, scoped_ids)

      case Scoping.editorial_read_for_affiliation(user, org_id, affiliation) do
        {:admin, _groups} -> true
        {:editor, groups} -> covers?(groups, group)
        _none -> false
      end
    end)
  end

  defp affiliation(user_id, memberships_by_user, scoped_ids) do
    case Map.get(memberships_by_user, user_id) do
      %{} = membership -> {:member, membership}
      nil -> if MapSet.member?(scoped_ids, user_id), do: :foreign_org, else: :unaffiliated
    end
  end

  defp group(stored_type_name, org),
    do: ContentTypes.scope_group_for_stored_name(stored_type_name, org)

  defp covers?(:all, _group), do: true
  defp covers?(_groups, nil), do: false
  defp covers?(groups, group), do: group in groups
end
