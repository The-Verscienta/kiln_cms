defmodule KilnCMS.CMS.Changes.RenameFieldReferences do
  @moduledoc """
  Moves what names a custom field by its key to the field's new name when it
  is renamed (#3374, #3902, #4027): the per-field **grants**, the content
  list's **saved views** and its **columns**, the **patterns** of the field's
  dynamic type, and the **other fields** that name it in a formula, a copied
  default or a selection. `Changes.SyncFieldValues` moves the stored values;
  this moves the rules about them.

  Left alone, a rename quietly changes who may do what. A grant entry names
  `custom_fields.<name>`, so after a rename it names a field that no longer
  exists:

    * a **write grant** (`field_grants`) that listed the field stops letting
      its editors write it;
    * a **read grant** (`field_read_grants`) that kept a private field visible
      stops keeping it visible, so its editors lose sight of it;
    * a saved view's custom-field conditions (`cf`) and field sort (`sort`)
      read as stale and stop narrowing;
    * a custom-field column an editor picked for the content list
      (`User.content_list_columns`) silently drops off
      (`KilnCMS.CMS.ListFields.resolve_columns/2`);
    * a token of the type's slug, alias or SEO pattern (`[field:<name>]`), or a
      reference in its title template, expands to nothing;
    * a computed field's formula reads it as blank, a default that copies it
      copies nothing, and a reference field's condition on it stops narrowing.

  ## What moves

  For a renamed **top-level** field, every grant entry `custom_fields.<old>`
  becomes `custom_fields.<new>`, and every `custom_fields.<old>.<sub>` (a
  group's sub-field, a flexible field's item type) becomes
  `custom_fields.<new>.<sub>`. For a renamed **group sub-field** or **item
  type** of a top-level field, `custom_fields.<parent>.<old>` becomes
  `custom_fields.<parent>.<new>`. Only the entries of the field's own type
  key (the content type's name) move; a field of the same name on another
  type is another field. Link fields, sub-fields of an item type
  and nested flexible fields are not grantable on their own
  (`KilnCMS.CMS.FieldAccess`), so their renames move nothing here.

  Where the grants live:

    * every **role** of the field's site;
    * every **membership** of the field's site;
    * the **user** column (the legacy, site-less grant), only when the field
      belongs to the default site, the site those grants were written for,
      and only for an account with no membership on any other site. The
      column is the last fallback on every site a user works on
      (`KilnCMS.Accounts.Scoping`), so moving it for a member of another site
      would change what they may do there, where the new name may be another
      field. Such an account's column is left as it is, as is every column
      when a field of another site is renamed: a site-less grant cannot tell
      its sites' fields apart;
    * a **copy** of the user column's list, on the account's membership of the
      field's site, whichever site that is (#3903).

  ### The copy onto the membership

  An account that is a member of the field's site and whose column names the
  field works there by that column only when neither the membership nor its
  custom role has a list for the type. Then the column's whole list for the
  type is written onto the membership with the field renamed, so the account
  may do there what it could before, and its column still serves its other
  sites. `field_grants` and `field_read_grants` are judged apart. An empty list
  is a list: nothing is copied over it. Nor is anything copied under a role that
  has its own, which already hides the column and which a copy would override.
  A list that doesn't name the field is not copied.

  The copy happens for an account whose column moves too, because
  `KilnCMS.Accounts.Scoping` reads a membership again within seconds and a
  session's account never.

  It lasts: from then on this membership no longer follows a change to the
  account's list, or to the role's, for the type. The team page shows it as the
  member's own.

  A saved view of the field's site whose `type` names the field's type has
  its `cf` conditions on the field and its `field:` / `-field:` sort moved.
  A view that names no type was saved with one type in play (a site with a
  single type, or an editor held to one), but does not say which. It moves too
  when no other top-level field of the site has the old name (an archived
  type's counts), as it can then mean no other field there now; otherwise it is
  left as it is. A view left stale by an earlier rename on one type follows a
  later rename of the same name on another, which nothing in it can tell apart.

  A renamed top-level field's name moves in every account's content-list
  columns for the field's site and type (`User.content_list_columns`,
  `%{org_id => %{type => [name]}}`). That map is keyed by site, so unlike
  the legacy grant column it moves for every account.

  A renamed top-level field of a **dynamic type** moves in that type's
  patterns: every `[field:<old>]` and `[field:<old>.<part>]` token of
  `slug_pattern`, `alias_pattern`, `seo_title_pattern` and
  `seo_description_pattern`, matched whole, and every reference in
  `title_template` (`KilnCMS.CMS.Computed.rename_reference/3`). A longer name
  that pushes one past its length limit refuses the rename, with an error on
  `name` saying which. A compiled type's patterns are code, in its `use` line:
  they are changed there, in the release that goes with the rename.

  A renamed top-level field's name also moves in the site's **other field
  definitions**, of a compiled type as of a dynamic one:

    * every reference in the formula (`compute`) of a computed field of the
      same type (`KilnCMS.CMS.Computed.rename_reference/3`). A longer name that
      pushes a formula past `Computed.max_length/0` refuses the rename, with an
      error on `name` saying whose;
    * the `default_field` of a field of the same type whose default is a copy
      of the renamed one. One exception: a public field's default does not
      follow onto a private field, which `Validations.DefaultSource` refuses.
      It keeps the old name and copies nothing;
    * the condition on the field in the `selection` of any reference field of
      the site, under the renamed field's type. Where the selection already
      has a condition under the new name, the moved one wins.

  Not moved: the names in a site's safety fields
  (`KilnCMS.CMS.SiteSafetyFields`), and what code or an API client names.
  A sub-field, item type or link field is named by none of the three above, so
  its rename moves none of them.

  A form opened before the rename still holds the old name.
  `Changes.AttributesUnchangedSinceRead` refuses its save when it edits a
  pattern, formula, default or selection the rename has moved. It does not
  refuse one that names the old field for the first time.

  An archived dynamic type's field moves all of them like any other: its
  values move too, and `:restore` brings the type back as it was. A field of a
  compiled type that is gone (`FieldDefinition.orphaned?/1`) moves nothing: no
  screen offers its grants or views any more.

  An entry already naming the new key is not duplicated: the list keeps the
  first, and a `cf` keeps one condition per field and operator (the moved
  one) in the content list's canonical order, trimmed from the end to the
  length a saved view stores.

  A destroy moves nothing and evicts nothing. A grant naming a deleted field
  grants nothing until a field of that name exists, as the team screen
  already allows (it shows such an entry as not found).

  ## How

  In the definition's own transaction, as an `after_action` (the path #3372
  opened for the values): the rename and the rules that name it commit
  together or not at all. Declared before `Changes.SyncFieldValues`, so this
  cheap rewrite runs (and can refuse) before that one locks every record
  carrying the key.

  As a system write, in SQL, not as the renaming admin:

    * roles are platform-admin only and memberships are org administration, so
      a site admin renaming a field could not write them, yet a rename that
      skipped them is the very bug this fixes;
    * it is upkeep of a name, not an access change anybody asked for: going
      through `Role`'s `:update` would end every member's live session
      (`Accounts.Changes.EvictRoleMembers`) for a rename that widens and
      narrows nothing;
    * going through `TypeDefinition`'s `:update` would judge patterns nobody
      edited and queue a title sweep and a second SEO sweep. The definition's
      own write already drops the cached type registry and re-fires the type
      once it commits (`Changes.BustTypeRegistry`);
    * going through `FieldDefinition`'s `:update` for each field that names the
      renamed one would run every validation on it, so a field with older,
      unrelated drift would refuse the rename.

  Only the rows that hold what moves are read, and they are read
  `FOR NO KEY UPDATE`: a grant list for the type that holds the moved entry
  (or, for a top-level field, an entry under it), a view naming the type,
  a column list naming the field. A role or membership with an unrelated
  grant for the same type is left out, as these locks are held until the
  definition commits, through the value rewrite. The exception is a member of
  the site whose account's column names the entry: the account, that membership
  and its custom role are all read and locked, whatever the last two grant.
  They decide whether the list is copied, and a role that gained a list in the
  meantime would be hidden by the copy.

  The one type row comes first, as it can refuse the rename. A field-sync
  import that also writes the type takes that row before the field's, so the
  two can deadlock: Postgres refuses one, and nothing is half done. Then the
  other field definitions, which can refuse too, in id order. Those of other
  types are among them, for their selections. A field-sync import locks its own
  set of definitions in its own order, and two renames whose formulas read each
  other's field lock each other's row, so either pair can deadlock the same
  way. Then roles. Then users, in one statement for their grants and columns,
  then memberships: the order `KilnCMS.Accounts.AccountLock` sets for account
  rows. Last a role that was assigned while the memberships were waited for.

  Rows are rewritten in Elixir and written back by id; a row nothing in moves
  is not written. `NO KEY` so that inserts referencing a locked account (its
  tokens, its audit events) do not wait for the rename. Timestamps are left
  alone, as the value sync leaves them.

  A failed statement, or a raise, refuses the rename with
  `KilnCMS.CMS.Errors.FieldValuesNotSynced` (`subject: :references`, which the
  fields admin words apart from a failed value rewrite), and is logged.
  Likewise a refusal after this change (the value sync's) rolls these rewrites back with the rename.

  ## Open sessions

  A live session keeps the user struct it loaded, so a user-column grant it
  holds would read the old key until it next loads the account. A member's
  session reads the copy on the membership instead, within the five seconds
  `KilnCMS.Accounts.Scoping` keeps an answer. An account with no membership at all has none to
  read: when its column moved, its sockets are dropped after the commit
  (`KilnCMS.Accounts.SessionEviction`), and the reconnect loads the account
  again. The user stays signed in. Nobody else's session is touched.
  """
  use Ash.Resource.Change
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.AfterCommit
  alias KilnCMS.CMS.Computed
  alias KilnCMS.CMS.Errors.FieldValuesNotSynced
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.Housekeeping
  alias KilnCMS.CMS.SavedView
  alias KilnCMS.CMS.TypeDefinition
  alias KilnCMS.Repo

  require Logger

  @prefix "custom_fields"

  # On the returned definition: the accounts whose open sessions hold the old
  # name and won't read it again (see the moduledoc).
  @stale_accounts :kiln_stale_grant_accounts

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.after_action(&rename(&1, &2))
    |> Ash.Changeset.after_transaction(&end_stale_sessions/2)
  end

  # After the commit, so that the reconnect reads the moved grants. Behind an
  # enclosing `AfterCommit.deferring/1` (a field-sync import) after that commit.
  defp end_stale_sessions(_changeset, {:ok, %{__metadata__: %{@stale_accounts => ids}}} = result) do
    AfterCommit.run(fn -> Enum.each(ids, &SessionEviction.evict(&1, :field_renamed)) end)
    result
  end

  defp end_stale_sessions(_changeset, result), do: result

  defp rename(%{action_type: :update} = changeset, definition) do
    from = changeset.data.name

    if from == definition.name or is_nil(definition.org_id) do
      {:ok, definition}
    else
      case safe_plan(definition, from) do
        :none -> {:ok, definition}
        {:ok, plan} -> apply_plan(plan, definition, from)
        {:error, reason} -> {:error, refused(from, definition.name, reason)}
      end
    end
  end

  defp rename(_changeset, definition), do: {:ok, definition}

  # A read that raises is a refusal like any other, not an unknown error.
  defp safe_plan(definition, from) do
    plan(definition, from)
  rescue
    error -> {:error, error}
  end

  # What moves: the type key, the grant entry rewrite, and (for a top-level
  # field) the saved-view field rename.
  defp plan(definition, from) do
    cond do
      FieldDefinition.orphaned?(definition) ->
        :none

      FieldDefinition.top_level?(definition) ->
        with_type(definition, fn type ->
          %{
            type: type,
            entry: top_level_entry(from, definition.name),
            match: {key([from]), true},
            view: {from, definition.name}
          }
        end)

      parent_id = definition.group_of_id || definition.flex_of_id ->
        nested_plan(parent_id, definition, from)

      # A link field rides on its reference's grant.
      true ->
        :none
    end
  end

  defp nested_plan(parent_id, definition, from) do
    case parent(parent_id, definition.org_id) do
      {:ok, parent} ->
        if FieldDefinition.top_level?(parent),
          do: with_type(parent, &nested_entry_plan(&1, parent.name, from, definition.name)),
          # A sub-field of an item type, or an item type of a nested flexible
          # field: not grantable on its own.
          else: :none

      :gone ->
        :none

      {:error, _reason} = error ->
        error
    end
  end

  defp nested_entry_plan(type, parent, from, to) do
    old = key([parent, from])
    new = key([parent, to])
    %{type: type, entry: &if(&1 == old, do: new, else: &1), match: {old, false}, view: nil}
  end

  defp with_type(definition, fun) do
    with {:ok, type} <- type_key(definition), do: {:ok, fun.(type)}
  end

  # From the row, archived or not: the registry lists live types only, and a
  # type that is restored has to find its references moved.
  defp type_key(%{type_definition_id: id, org_id: org_id}) when is_binary(id) do
    case KilnCMS.CMS.get_type_definition_including_archived(id,
           actor: Housekeeping.system(:cms_registry),
           tenant: org_id,
           not_found_error?: false
         ) do
      {:ok, %{name: name}} -> {:ok, name}
      {:ok, nil} -> {:error, :unresolved}
      {:error, error} -> {:error, error}
    end
  end

  defp type_key(%{content_type: type}), do: {:ok, to_string(type)}

  defp top_level_entry(from, to) do
    old = key([from])
    old_prefix = old <> "."
    new = key([to])

    fn
      ^old ->
        new

      entry ->
        if String.starts_with?(entry, old_prefix),
          do: new <> String.replace_prefix(entry, old, ""),
          else: entry
    end
  end

  defp key(path), do: Enum.join([@prefix | path], ".")

  defp parent(id, org_id) do
    case KilnCMS.CMS.get_field_definition(id,
           actor: Housekeeping.system(:cms_registry),
           tenant: org_id,
           not_found_error?: false
         ) do
      {:ok, %{} = parent} -> {:ok, parent}
      {:ok, nil} -> :gone
      {:error, error} -> {:error, error}
    end
  end

  defp apply_plan(plan, definition, from) do
    org = Ecto.UUID.dump!(definition.org_id)

    # The type row and the other definitions first: they can refuse. Users, then
    # memberships: the order every account path takes its locks in
    # (`KilnCMS.Accounts.AccountLock`); a role is no account row.
    with :ok <- rewrite_patterns(org, definition, plan),
         :ok <- rewrite_definitions(org, definition, plan),
         :ok <- rewrite_roles(org, plan),
         {:ok, accounts} <- rewrite_users(definition.org_id, org, plan),
         :ok <- rewrite_memberships(org, plan, accounts.grants),
         :ok <- rewrite_views(org, definition, plan) do
      {:ok, Ash.Resource.put_metadata(definition, @stale_accounts, accounts.stale)}
    else
      {:error, %InvalidAttribute{}} = too_long -> too_long
      {:error, reason} -> {:error, refused(from, definition.name, reason)}
    end
  rescue
    error -> {:error, refused(from, definition.name, error)}
  end

  # Writes back, by id, each row whose rewritten values differ; stops at the
  # first failed write.
  defp write_changed(rows, rewrite, write) do
    Enum.reduce_while(rows, :ok, fn [id | values], :ok ->
      rewritten = rewrite.(values)
      if rewritten == values, do: {:cont, :ok}, else: continue_on_ok(write.(id, rewritten))
    end)
  end

  defp continue_on_ok({:ok, _result}), do: {:cont, :ok}
  defp continue_on_ok({:error, _reason} = error), do: {:halt, error}

  # --- grants -----------------------------------------------------------------

  # Only a row whose grant list for the type holds the moved entry is read,
  # and so locked: `$3` is the old entry, and `$4` whether an entry under it
  # (`<old>.<x>`) moves too. A value that is not a list matches nothing.
  # Compared with `left/2`, not `LIKE`, so a `_` in a name is no wildcard.
  @holds_entry """
  (EXISTS (SELECT 1 FROM jsonb_array_elements_text(
             CASE WHEN jsonb_typeof(field_grants -> $2) = 'array'
                  THEN field_grants -> $2 ELSE '[]'::jsonb END) AS e(v)
            WHERE e.v = $3::text
               OR ($4::boolean AND left(e.v, length($3::text) + 1) = $3::text || '.'))
   OR EXISTS (SELECT 1 FROM jsonb_array_elements_text(
             CASE WHEN jsonb_typeof(field_read_grants -> $2) = 'array'
                  THEN field_read_grants -> $2 ELSE '[]'::jsonb END) AS e(v)
            WHERE e.v = $3::text
               OR ($4::boolean AND left(e.v, length($3::text) + 1) = $3::text || '.')))
  """

  # Also the roles held by members whose own column names the entry: whether
  # such a role has a list for the type decides if the column is copied onto the
  # membership, so it may not change until the commit.
  @select_roles """
  SELECT id, field_grants, field_read_grants FROM roles
   WHERE org_id = $1
     AND (#{@holds_entry}
          OR id IN (SELECT role_id FROM org_memberships
                     WHERE organization_id = $1
                       AND user_id IN (SELECT id FROM users WHERE #{@holds_entry})))
   ORDER BY id FOR NO KEY UPDATE
  """

  # The memberships that hold the entry, and those of the accounts whose own
  # column does (`$5`).
  @select_memberships """
  SELECT id, user_id, role_id, field_grants, field_read_grants FROM org_memberships
   WHERE organization_id = $1 AND (user_id = ANY($5::uuid[]) OR #{@holds_entry})
   ORDER BY id FOR NO KEY UPDATE
  """

  # In a statement of its own, after the memberships are locked: a role assigned
  # while that waited is read as it is now. `@select_roles` holds the others.
  @select_role_lists """
  SELECT id, field_grants -> $2, field_read_grants -> $2 FROM roles
   WHERE id = ANY($1::uuid[]) ORDER BY id FOR SHARE
  """

  # One pass over users, so their rows are locked once, in id order:
  #
  #   * the legacy grant columns, for an account whose grants hold the entry.
  #     The columns themselves move when the field is on the default site
  #     (`$5`) and the account has no membership on any other site (see the
  #     moduledoc). An account with a membership on the field's site is read,
  #     and locked, for the copy that membership may get, whether they move or
  #     not;
  #   * the content list's columns (`content_list_columns`, `$6` the org id
  #     as its map key, `$7` the old name, NULL when no column can name the
  #     field), which are per site, so any account.
  @select_users """
  SELECT u.id, u.field_grants, u.field_read_grants, u.content_list_columns,
         ($5::boolean AND NOT EXISTS (SELECT 1 FROM org_memberships m
                                       WHERE m.user_id = u.id AND m.organization_id <> $1)),
         EXISTS (SELECT 1 FROM org_memberships m WHERE m.user_id = u.id)
    FROM users u
   WHERE (#{@holds_entry}
          AND (EXISTS (SELECT 1 FROM org_memberships m
                        WHERE m.user_id = u.id AND m.organization_id = $1)
               OR ($5::boolean AND NOT EXISTS (SELECT 1 FROM org_memberships m
                                                WHERE m.user_id = u.id))))
      OR (u.content_list_columns -> $6::text -> $2) ? $7::text
   ORDER BY u.id FOR NO KEY UPDATE OF u
  """

  defp rewrite_roles(org, plan) do
    {old, prefix?} = plan.match

    with {:ok, %{rows: rows}} <- Repo.query(@select_roles, [org, plan.type, old, prefix?]) do
      write_changed(
        rows,
        fn [write, read] -> [rewrite_grant_map(write, plan), rewrite_grant_map(read, plan)] end,
        fn id, [write, read] ->
          Repo.query(
            "UPDATE roles SET field_grants = $2, field_read_grants = $3 WHERE id = $1",
            [id, write, read]
          )
        end
      )
    end
  end

  # `account_grants` is `rewrite_users/3`'s: the columns as they were before the
  # rename, by account id.
  defp rewrite_memberships(org, plan, account_grants) do
    {old, prefix?} = plan.match
    params = [org, plan.type, old, prefix?, Map.keys(account_grants)]

    with {:ok, %{rows: rows}} <- Repo.query(@select_memberships, params),
         {:ok, role_lists} <- role_lists(rows, plan.type, account_grants) do
      write_changed(
        rows,
        fn [user_id, role_id, write, read] ->
          {account_write, account_read} = Map.get(account_grants, user_id, {nil, nil})
          {role_write, role_read} = Map.get(role_lists, role_id, {nil, nil})

          [
            user_id,
            role_id,
            rewrite_membership_map(write, role_write, account_write, plan),
            rewrite_membership_map(read, role_read, account_read, plan)
          ]
        end,
        fn id, [_user_id, _role_id, write, read] ->
          Repo.query(
            "UPDATE org_memberships SET field_grants = $2, field_read_grants = $3 WHERE id = $1",
            [id, write, read]
          )
        end
      )
    end
  end

  # What the custom roles of the members that may get a copy hold for the type.
  defp role_lists(memberships, type, account_grants) do
    ids =
      for [_id, user_id, role_id | _maps] <- memberships,
          role_id && is_map_key(account_grants, user_id),
          uniq: true,
          do: role_id

    with {:ok, %{rows: rows}} <- Repo.query(@select_role_lists, [ids, type]),
         do: {:ok, Map.new(rows, fn [id, write, read] -> {id, {write, read}} end)}
  end

  @doc false
  # One of a membership's grant maps after the rename: its own list for the type
  # moved, or, when neither it nor its custom role has one, the account's list
  # copied onto it, moved. `KilnCMS.Accounts.Scoping` resolves in that order,
  # and an empty list is a list there. The account's list is copied whole, and
  # only when the rename moves something in it.
  @spec rewrite_membership_map(term(), term(), term(), map()) :: term()
  def rewrite_membership_map(own, role_list, account, %{type: type} = plan) do
    with false <- has_list?(own, type) or is_list(role_list),
         moved when moved != account <- rewrite_grant_map(account, plan) do
      Map.put(if(is_map(own), do: own, else: %{}), type, Map.fetch!(moved, type))
    else
      _own_list_or_unmoved -> rewrite_grant_map(own, plan)
    end
  end

  defp has_list?(%{} = grants, type), do: is_list(Map.get(grants, type))
  defp has_list?(_grants, _type), do: false

  # `grants`: the grant columns that name the entry, as they were, by account
  # id. `stale`: the
  # accounts whose columns moved and that have no membership. Nothing reads
  # those again while a session lives; a member's open session reads the copy on
  # the membership.
  defp rewrite_users(org_id, org, plan) do
    {old, prefix?} = plan.match
    legacy? = org_id == Accounts.default_org_id()
    column_from = with {from, _to} <- plan.view, do: from

    params = [org, plan.type, old, prefix?, legacy?, org_id, column_from]

    with {:ok, %{rows: rows}} <- Repo.query(@select_users, params),
         :ok <- write_users(rows, plan, org_id) do
      {:ok,
       %{
         grants: for([id, w, r | _] <- rows, moves?(w, r, plan), into: %{}, do: {id, {w, r}}),
         stale:
           for(
             [id, w, r, _columns, true, false] <- rows,
             moves?(w, r, plan),
             do: Ecto.UUID.load!(id)
           )
       }}
    end
  end

  defp write_users(rows, plan, org_id) do
    write_changed(
      rows,
      &rewrite_user(&1, plan, org_id),
      fn id, [write, read, columns, _legacy?, _member?] ->
        Repo.query(
          "UPDATE users SET field_grants = $2, field_read_grants = $3, " <>
            "content_list_columns = $4 WHERE id = $1",
          [id, write, read, columns]
        )
      end
    )
  end

  defp moves?(write, read, plan),
    do: rewrite_grant_map(write, plan) != write or rewrite_grant_map(read, plan) != read

  defp rewrite_user([write, read, columns, legacy?, member?], plan, org_id) do
    {write, read} =
      if legacy?,
        do: {rewrite_grant_map(write, plan), rewrite_grant_map(read, plan)},
        else: {write, read}

    [write, read, rewrite_columns(columns, org_id, plan), legacy?, member?]
  end

  @doc false
  # `User.content_list_columns` (`%{org_id => %{type => [name]}}`) with the
  # renamed field's name moved in its org's entry for the type, kept unique
  # in order. Anything else, or a list nothing in moves, is left as it is.
  @spec rewrite_columns(term(), String.t(), map()) :: term()
  def rewrite_columns(%{} = columns, org_id, %{type: type, view: {from, to}}) do
    with %{} = for_org <- Map.get(columns, org_id),
         names when is_list(names) <- Map.get(for_org, type),
         true <- from in names do
      moved = names |> Enum.map(&if(&1 == from, do: to, else: &1)) |> Enum.uniq()
      Map.put(columns, org_id, Map.put(for_org, type, moved))
    else
      _unmoved -> columns
    end
  end

  def rewrite_columns(columns, _org_id, _plan), do: columns

  @doc false
  # The grant map with `plan.type`'s entries moved, kept unique in their
  # order. Anything that is not a list of strings is left as it is: the shape
  # validation guards what is written, and this is not the place to repair it.
  # A list nothing in moves is left as it is, duplicates and all.
  @spec rewrite_grant_map(term(), map()) :: term()
  def rewrite_grant_map(%{} = grants, %{type: type, entry: entry}) do
    with entries when is_list(entries) <- Map.get(grants, type),
         true <- Enum.all?(entries, &is_binary/1),
         moved = Enum.map(entries, entry),
         false <- moved == entries do
      Map.put(grants, type, Enum.uniq(moved))
    else
      _unmoved -> grants
    end
  end

  def rewrite_grant_map(grants, _plan), do: grants

  # --- the type's patterns ----------------------------------------------------

  @patterns [
    :slug_pattern,
    :alias_pattern,
    :seo_title_pattern,
    :seo_description_pattern,
    :title_template
  ]

  @select_patterns "SELECT id, #{Enum.join(@patterns, ", ")} FROM type_definitions " <>
                     "WHERE id = $1 AND org_id = $2 FOR NO KEY UPDATE"

  @update_patterns "UPDATE type_definitions SET " <>
                     (@patterns
                      |> Enum.with_index(2)
                      |> Enum.map_join(", ", fn {column, at} -> "#{column} = $#{at}" end)) <>
                     " WHERE id = $1"

  # Only a top-level field of a dynamic type is named by a stored pattern.
  defp rewrite_patterns(org, %{type_definition_id: type_id}, %{view: {from, to}})
       when is_binary(type_id) do
    with {:ok, %{rows: rows}} <- Repo.query(@select_patterns, [Ecto.UUID.dump!(type_id), org]),
         :ok <- patterns_fit(rows, from, to) do
      write_changed(
        rows,
        &rewrite_pattern_values(&1, from, to),
        fn id, values -> Repo.query(@update_patterns, [id | values]) end
      )
    end
  end

  defp rewrite_patterns(_org, _definition, _plan), do: :ok

  defp rewrite_pattern_values(values, from, to) do
    @patterns
    |> Enum.zip(values)
    |> Enum.map(fn {pattern, value} -> rewrite_pattern(pattern, value, from, to) end)
  end

  @doc false
  # One stored pattern with the field `from` renamed `to`. The whole token is
  # matched, as `Kiln.Tokens` reads one, so `[field:size2]` is another field.
  @spec rewrite_pattern(atom(), String.t() | nil, String.t(), String.t()) :: String.t() | nil
  def rewrite_pattern(_pattern, nil, _from, _to), do: nil

  def rewrite_pattern(:title_template, template, from, to),
    do: Computed.rename_reference(template, from, to)

  def rewrite_pattern(_pattern, value, from, to) do
    Regex.replace(
      ~r/\[field:#{Regex.escape(from)}((?:\.[a-z0-9:._-]+)?)\]/,
      value,
      fn _token, part -> "[field:#{to}#{part}]" end
    )
  end

  # A pattern the rename does not lengthen is not judged here.
  defp patterns_fit(rows, from, to) do
    too_long =
      for [_id | values] <- rows,
          {pattern, value} <- Enum.zip(@patterns, values),
          is_binary(value),
          moved = String.length(rewrite_pattern(pattern, value, from, to)),
          moved > String.length(value) and moved > max_length(pattern),
          do: pattern

    case too_long do
      [] -> :ok
      [pattern | _] -> {:error, too_long(pattern)}
    end
  end

  defp max_length(pattern),
    do: Ash.Resource.Info.attribute(TypeDefinition, pattern).constraints[:max_length]

  defp too_long(pattern) do
    InvalidAttribute.exception(
      field: :name,
      message:
        gettext(
          "is too long for this type's %{pattern}, which names the field and can hold at most %{count} characters. Choose a shorter name, or shorten the pattern first.",
          pattern: pattern_label(pattern),
          count: max_length(pattern)
        )
    )
  end

  defp pattern_label(:slug_pattern), do: gettext("slug pattern")
  defp pattern_label(:alias_pattern), do: gettext("path alias pattern")
  defp pattern_label(:seo_title_pattern), do: gettext("SEO title pattern")
  defp pattern_label(:seo_description_pattern), do: gettext("SEO description pattern")
  defp pattern_label(:title_template), do: gettext("title template")

  # --- the other field definitions --------------------------------------------

  # `$3`/`$4` are the renamed field's owner (one of them NULL), `$5` its type
  # key and `$6` the old name. The two flags say which of the row's own settings
  # can name the field: a row of another type is matched by its selection alone,
  # and its formula and default mean that type's field of the same name.
  #
  # Whether the renamed field is private is read from its row, which this write
  # has updated: the struct holds what the caller read of a setting the write
  # does not change.
  @names_in_formula """
  ((type_definition_id = $3 OR content_type = $4)
   AND field_type = 'computed' AND position($6::text IN compute) > 0)
  """

  @copies_field """
  ((type_definition_id = $3 OR content_type = $4)
   AND default_source = 'copy_of' AND default_field = $6::text
   AND (private OR NOT (SELECT f.private FROM field_definitions f WHERE f.id = $2)))
  """

  @select_definitions """
  SELECT id, label, compute, default_field, selection,
         COALESCE(#{@names_in_formula}, false), COALESCE(#{@copies_field}, false)
    FROM field_definitions
   WHERE org_id = $1 AND id <> $2
     AND (#{@names_in_formula} OR #{@copies_field}
          OR (selection -> 'by_type' -> $5::text -> 'fields') ? $6::text)
   ORDER BY id FOR NO KEY UPDATE
  """

  # Only a top-level field is named by another definition.
  defp rewrite_definitions(_org, _definition, %{view: nil}), do: :ok

  defp rewrite_definitions(org, definition, %{type: type, view: {from, to}}) do
    params = [
      org,
      Ecto.UUID.dump!(definition.id),
      definition.type_definition_id && Ecto.UUID.dump!(definition.type_definition_id),
      definition.content_type && to_string(definition.content_type),
      type,
      from
    ]

    with {:ok, %{rows: rows}} <- Repo.query(@select_definitions, params),
         :ok <- formulas_fit(rows, from, to) do
      write_changed(
        rows,
        &rewrite_definition(&1, type, from, to),
        fn id, [_label, compute, default_field, selection, _formula?, _copies?] ->
          Repo.query(
            "UPDATE field_definitions SET compute = $2, default_field = $3, selection = $4 " <>
              "WHERE id = $1",
            [id, compute, default_field, selection]
          )
        end
      )
    end
  end

  defp rewrite_definition(
         [label, compute, default_field, selection, formula?, copies?],
         type,
         from,
         to
       ) do
    [
      label,
      if(formula?, do: Computed.rename_reference(compute, from, to), else: compute),
      if(copies?, do: to, else: default_field),
      rewrite_selection(selection, type, from, to),
      formula?,
      copies?
    ]
  end

  @doc false
  # A reference field's `selection` with its condition on `type`'s field `from`
  # moved to `to`. The moved condition wins a clash: it is the one on a field
  # that exists. A map of any other shape is left as it is.
  @spec rewrite_selection(term(), String.t(), String.t(), String.t()) :: term()
  def rewrite_selection(
        %{"by_type" => %{} = by_type} = selection,
        type,
        from,
        to
      ) do
    case by_type do
      %{^type => %{"fields" => %{^from => condition} = fields} = entry} ->
        moved = fields |> Map.delete(from) |> Map.put(to, condition)
        %{selection | "by_type" => %{by_type | type => %{entry | "fields" => moved}}}

      _unnamed ->
        selection
    end
  end

  def rewrite_selection(selection, _type, _from, _to), do: selection

  # Counted as the parser counts, without the spaces around the formula. A
  # formula the rename does not lengthen is not judged here.
  defp formulas_fit(rows, from, to) do
    Enum.find_value(rows, :ok, fn [_id, label, compute, _default, _selection, formula?, _copies?] ->
      if formula? and overflows?(compute, from, to), do: {:error, formula_too_long(label)}
    end)
  end

  defp overflows?(compute, from, to) do
    moved = compute |> Computed.rename_reference(from, to) |> trimmed_length()
    moved > trimmed_length(compute) and moved > Computed.max_length()
  end

  defp trimmed_length(formula), do: formula |> String.trim() |> String.length()

  defp formula_too_long(label) do
    InvalidAttribute.exception(
      field: :name,
      message:
        gettext(
          "is too long for the formula of %{field}, which names this field and can hold at most %{count} characters. Choose a shorter name, or shorten the formula first.",
          field: label,
          count: Computed.max_length()
        )
    )
  end

  # --- saved views ------------------------------------------------------------

  # `$3` is the old name. A view that names no type means this field only when
  # no other top-level field of the site has that name; the definition itself
  # already carries the new one.
  @select_views """
  SELECT id, params FROM saved_views
   WHERE org_id = $1
     AND (params ->> 'type' = $2
          OR (COALESCE(params ->> 'type', '') IN ('', 'all')
              AND NOT EXISTS (SELECT 1 FROM field_definitions f
                               WHERE f.org_id = $1 AND f.name = $3 AND f.id <> $4
                                 AND f.link_of_id IS NULL AND f.group_of_id IS NULL
                                 AND f.flex_of_id IS NULL)))
   ORDER BY id FOR NO KEY UPDATE
  """

  defp rewrite_views(_org, _definition, %{view: nil}), do: :ok

  defp rewrite_views(org, definition, %{type: type, view: {from, to}}) do
    select = Repo.query(@select_views, [org, type, from, Ecto.UUID.dump!(definition.id)])

    with {:ok, %{rows: rows}} <- select do
      write_changed(
        rows,
        fn [params] -> [rewrite_view_params(params, from, to)] end,
        fn id, [params] ->
          Repo.query("UPDATE saved_views SET params = $2 WHERE id = $1", [id, params])
        end
      )
    end
  end

  @doc false
  # A saved view's `params` with the field `from` renamed `to` in its `cf`
  # conditions and its field sort (`KilnCMSWeb.EditorLive.Filters`).
  @spec rewrite_view_params(term(), String.t(), String.t()) :: term()
  def rewrite_view_params(%{} = params, from, to) do
    params
    |> rewrite_param("cf", &rewrite_cf(&1, from, to))
    |> rewrite_param("sort", &rewrite_sort(&1, from, to))
  end

  def rewrite_view_params(params, _from, _to), do: params

  defp rewrite_param(params, key, fun) do
    case Map.get(params, key) do
      value when is_binary(value) -> Map.put(params, key, fun.(value))
      _other -> params
    end
  end

  defp rewrite_sort("field:" <> from, from, to), do: "field:" <> to
  defp rewrite_sort("-field:" <> from, from, to), do: "-field:" <> to
  defp rewrite_sort(sort, _from, _to), do: sort

  # `field:op:value` segments joined by `;`, the field URL-encoded, in
  # canonical order (by field, then op), one condition per field and op. A
  # `cf` that names no `from` is returned untouched, byte for byte; a segment
  # that does not parse is kept as it was, after the others (the list reads it
  # as absent either way).
  defp rewrite_cf(cf, from, to) do
    segments = cf |> String.split(";", trim: true) |> Enum.map(&parse_segment/1)

    if Enum.any?(segments, &match?({^from, _op, _value}, &1)) do
      {conditions, raw} = Enum.split_with(segments, &is_tuple/1)

      {moved, kept} = Enum.split_with(conditions, &match?({^from, _op, _value}, &1))

      encoded =
        moved
        |> Enum.map(fn {_from, op, value} -> {to, op, value} end)
        # The moved condition wins a clash: it is the one on a field that exists.
        |> Enum.concat(kept)
        |> Enum.uniq_by(fn {field, op, _value} -> {field, op} end)
        |> Enum.sort_by(fn {field, op, _value} -> {field, op} end)
        |> Enum.map(&encode_segment/1)

      encoded |> Kernel.++(raw) |> fit_cf()
    else
      cf
    end
  end

  # A longer name can push `cf` past what a saved view stores
  # (`SavedView.max_cf_length/0`): drop from the end until it fits, as the
  # content list does when it reads one (`Filters`), rather than store a `cf`
  # the view's next save would drop whole.
  defp fit_cf(segments) do
    cf = Enum.join(segments, ";")

    if String.length(cf) <= SavedView.max_cf_length() or segments == [],
      do: cf,
      else: segments |> Enum.drop(-1) |> fit_cf()
  end

  defp encode_segment({field, op, value}),
    do: URI.encode_www_form(field) <> ":" <> op <> ":" <> value

  # The field decoded, the op and the still-encoded value; the raw segment
  # when it does not parse.
  defp parse_segment(segment) do
    with [field, op, value] <- String.split(segment, ":", parts: 3),
         {:ok, field} <- decode(field) do
      {field, op, value}
    else
      _ -> segment
    end
  end

  defp decode(part) do
    decoded = URI.decode_www_form(part)
    if String.valid?(decoded), do: {:ok, decoded}, else: :error
  rescue
    ArgumentError -> :error
  end

  # --- refusal ----------------------------------------------------------------

  defp refused(from, to, reason) do
    error =
      FieldValuesNotSynced.exception(
        subject: :references,
        operation: "#{inspect(from)} to #{inspect(to)}",
        reason: reason
      )

    Logger.error("custom_fields: #{Exception.message(error)}")
    error
  end
end
