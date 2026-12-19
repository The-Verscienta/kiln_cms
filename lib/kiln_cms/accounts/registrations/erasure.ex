defmodule KilnCMS.Accounts.Registrations.Erasure do
  @moduledoc """
  Whether rejecting a registration may erase the account (#2514).

  A site with `SiteRegistration.rejected_accounts` set to `:erase_unconfirmed`
  erases a rejected applicant's account (`Changes.EraseRejectedAccount`), but
  only an account that is **nothing but that application**. Erasure cannot be
  undone, and it frees the address, so `check/1` keeps the account unless all
  of these hold:

    * the address was never confirmed. A confirmed rejection is always kept:
      it is what stops the same person registering here again;
    * the registration created the account (`created_account`), so it is not
      somebody's existing account that happened to apply;
    * the account is not already erased, its standing role is `:viewer`, it
      holds no live temporary grant (on the account or on this membership) and
      no audiences, on the account or on this membership (#3397: audiences a
      platform admin set on the waiting row, #2783, are a deliberate grant,
      and they block like a live temporary one);
    * it has no other membership, of any status, on any site;
    * nothing references it: no paid membership, no API key (revoked ones
      included), no content, version, comment, task, media item, release,
      invitation sent, consent recorded, or event it acted in (`blocking/0`).

  Whether the row was still awaiting a decision when it was locked is the
  rejection's own check (`DecideRegistration`), not this one's.

  ## A static list, pinned

  `blocking/0` names every `(table, column)` that may point at an account and
  stops an erasure, and `handled/0` the ones erasure itself scrubs or deletes
  (`Changes.AnonymizeUser`). Written down, not discovered from `pg_constraint`
  at run time: half of them have no foreign key (billing, the history and
  security logs), and a list that changes with the schema would let a new
  table quietly stop blocking. `KilnCMS.Accounts.RegistrationErasureTest`
  holds the two lists to the database instead: every foreign key to `users`
  must be on one of them, and every column on them must exist.

  The one part not written out is content: every compiled content type (and
  the `Entry` tier) gets `author_id` and its versions' `user_id` from
  `KilnCMS.CMS.Content`, so those two columns are read off the registry
  (`ContentTypes.blocks_resources/0`). A project overlay's own types block an
  erasure exactly as pages and posts do, with nothing for the overlay to list.

  ## Under the lock

  `check/1` is one query, run after the account's row is locked
  `FOR UPDATE` (`KilnCMS.Accounts.AccountLock`). Every path that attaches
  something to an account takes the same row first, so what this reads cannot
  change under it, and a confirmation that committed while the erasure waited
  for the lock is seen (READ COMMITTED reads a fresh snapshot per statement).
  """

  require Logger

  alias KilnCMS.Accounts.Registrations
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Repo

  # Point at an account and stop its erasure. The account is more than an
  # application while any of these has a row for it. Content tables and their
  # versions are added from the registry (`content_blocking/0`).
  @blocking [
    # Accounts and billing
    {"api_keys", "user_id"},
    {"invitations", "invited_by_id"},
    {"billing_memberships", "user_id"},
    {"billing_membership_events", "user_id"},
    {"billing_membership_events", "actor_id"},
    {"newsletter_sends", "sent_by_id"},
    # Content history beyond each type's own versions
    {"document_events", "actor_id"},
    {"history_anchors", "actor_id"},
    {"content_consents", "recorded_by_id"},
    {"comments", "author_id"},
    {"comments", "resolved_by_id"},
    {"media_items", "uploaded_by_id"},
    {"content_releases", "creator_id"},
    {"content_releases", "triggered_by_id"},
    {"release_items", "added_by_id"},
    {"tasks", "assignee_id"},
    {"tasks", "completed_by_id"},
    {"tasks", "creator_id"},
    {"site_code_injection_versions", "user_id"},
    # Somebody else's inbox names them as the one who acted
    {"notifications", "actor_id"}
  ]

  # Point at an account and are the erasure's own to scrub or delete
  # (`Changes.AnonymizeUser`), so they do not stop it. `org_memberships` is
  # neither: the rejected row is the application itself, and any other row
  # blocks (`check/1` asks that separately).
  @handled [
    {"notifications", "user_id"},
    {"passkeys", "user_id"},
    {"push_subscriptions", "user_id"},
    {"saved_views", "owner_id"},
    {"user_identities", "user_id"},
    # Deleted by `KilnCMS.Newsletter.forget_member/1` (#2991). It used to
    # block, conservatively, while erasure left the rows behind.
    {"newsletter_subscribers", "user_id"},
    {"security_events", "actor_id"},
    {"security_events", "target_id"},
    {"instance_security_events", "actor_id"},
    {"instance_security_events", "target_id"}
  ]

  @checks [
    confirmed: "u.confirmed_at IS NOT NULL",
    not_created_here: "NOT m.created_account",
    erased: "u.anonymized_at IS NOT NULL",
    not_viewer: "u.role <> 'viewer'",
    live_grant:
      "(u.granted_role IS NOT NULL AND u.granted_role_expires_at > (now() AT TIME ZONE 'utc')) OR " <>
        "(m.granted_role IS NOT NULL AND m.granted_role_expires_at > (now() AT TIME ZONE 'utc'))",
    audiences:
      "coalesce(cardinality(u.audiences), 0) > 0 OR coalesce(cardinality(m.audiences), 0) > 0",
    other_membership:
      "EXISTS (SELECT 1 FROM org_memberships o WHERE o.user_id = u.id AND o.id <> m.id)"
  ]

  @typedoc "Why an account is kept rather than erased."
  @type reason ::
          :confirmed
          | :not_created_here
          | :erased
          | :not_viewer
          | :live_grant
          | :audiences
          | :other_membership
          | {:referenced, String.t()}
          | :not_found

  @doc "Every `{table, column}` whose rows keep an account from being erased."
  @spec blocking() :: [{String.t(), String.t()}]
  def blocking, do: Enum.uniq(@blocking ++ content_blocking())

  # Every content table's `author_id` and its versions table's `user_id`, in
  # registry order. Both columns come from `KilnCMS.CMS.Content`, so every
  # compiled type has them; the registry is fixed at compile time.
  # Module.concat on a module Kiln already defines (a registered resource or its AshPaperTrail
  # Version twin): no new atom from input.
  # sobelow_skip ["DOS.ModuleConcat"]
  defp content_blocking do
    for {_type, resource} <- ContentTypes.blocks_resources(),
        {table_of, column} <- [
          {resource, "author_id"},
          {Module.concat(resource, Version), "user_id"}
        ] do
      {AshPostgres.DataLayer.Info.table(table_of), column}
    end
  end

  @doc "Every `{table, column}` an erasure scrubs or deletes itself, so it does not block."
  @spec handled() :: [{String.t(), String.t()}]
  def handled, do: @handled

  @doc """
  `:erasable` when the account of `membership` (a registration being rejected)
  is nothing but that application, `{:keep, reason}` otherwise, with the first
  reason found. Must run under the account's `AccountLock.exclusive/1`.
  """
  @spec check(KilnCMS.Accounts.OrgMembership.t()) :: :erasable | {:keep, reason()}
  # sobelow_skip ["SQL.Query"]
  def check(%{id: membership_id, user_id: user_id}) do
    # The statement is built from `@checks` and `blocking/0` (names this
    # module and the compiled registry supply, never input); only the two ids
    # are parameters.
    #
    # It runs while the account's row is locked, so every column in
    # `blocking/0` leads an index of its own (#2526): each `EXISTS` is an
    # index probe, not a scan to the end of a table that has no rows for this
    # account. Those indexes carry no `org_id` in front (`all_tenants?`), since
    # this lookup names no site. `KilnCMS.Accounts.ErasureIndexesTest` fails a
    # core blocking column added without one. Not yet covered: the `author_id`
    # of a project overlay's own content types, which `KilnCMS.CMS.Content`
    # does not index (core tables have hand-made `<table>_author_id_index`es).
    blocking = blocking()

    case Repo.query!(sql(blocking), [Ecto.UUID.dump!(user_id), Ecto.UUID.dump!(membership_id)]) do
      %{rows: [flags]} -> verdict(reasons(blocking), flags)
      %{rows: []} -> {:keep, :not_found}
    end
  end

  @doc """
  Of `membership_ids`, the registrations on `org_id` whose account
  `check/1` would find erasable right now, as a set of ids: one query for the
  lot, for the console's reject dialog to predict an erasure (#2515).

  **Advisory only.** It takes no lock, so what it reads may change before a
  rejection runs, and it must never decide whether anything is erased: the
  rejection asks `check/1` again under the account's lock, and that answer is
  the one that counts. It names no reason, only erasable or not, so a caller
  cannot show an admin of one site why an applicant is kept (a membership or
  content elsewhere). Rows on another site are never returned. A flag that
  reads `NULL` counts as unset, as it does in `check/1`, so the two agree.
  """
  @spec advisory_erasable_ids(Ash.UUID.t(), [Ash.UUID.t()]) :: MapSet.t(Ash.UUID.t())
  def advisory_erasable_ids(_org_id, []), do: MapSet.new()

  # sobelow_skip ["SQL.Query"]
  def advisory_erasable_ids(org_id, membership_ids) when is_binary(org_id) do
    # Built from the same names as `sql/1`; the ids are the only parameters.
    case Repo.query(advisory_sql(blocking()), [
           Enum.map(membership_ids, &Ecto.UUID.dump!/1),
           Ecto.UUID.dump!(org_id)
         ]) do
      {:ok, %{rows: rows}} ->
        MapSet.new(rows, fn [id] -> Ecto.UUID.load!(id) end)

      # Advisory only: a failed read predicts "kept" for every row (so the
      # console asks for no erasure) rather than failing the page load.
      {:error, error} ->
        Logger.warning(
          "registration erasure prediction failed, predicting kept: " <> Exception.message(error)
        )

        MapSet.new()
    end
  end

  defp advisory_sql(blocking) do
    """
    SELECT m.id
    FROM users u
    JOIN org_memberships m ON m.user_id = u.id
    WHERE m.id = ANY($1::uuid[]) AND m.organization_id = $2
    #{Enum.map_join(flags(blocking), "\n", &"  AND NOT coalesce((#{&1}), false)")}
    """
  end

  defp reasons(blocking),
    do: Keyword.keys(@checks) ++ Enum.map(blocking, fn {t, c} -> {:referenced, "#{t}.#{c}"} end)

  # One SQL condition per reason, in `reasons/1` order.
  defp flags(blocking) do
    Keyword.values(@checks) ++
      Enum.map(blocking, fn {t, c} ->
        ~s|EXISTS (SELECT 1 FROM "#{t}" x WHERE x."#{c}" = u.id)|
      end)
  end

  defp sql(blocking) do
    """
    SELECT
    #{Enum.map_join(flags(blocking), ",\n", &"  (#{&1})")}
    FROM users u
    JOIN org_memberships m ON m.user_id = u.id
    WHERE u.id = $1 AND m.id = $2
    """
  end

  # The first reason whose flag is set, in `reasons/1` order.
  defp verdict(reasons, flags) do
    case Enum.find(Enum.zip(reasons, flags), fn {_reason, set?} -> set? end) do
      nil -> :erasable
      {reason, true} -> {:keep, reason}
    end
  end

  @doc """
  Whether `actor` may erase on `org_id`: a **standing** admin there, the
  platform's or the site's, not one by a temporary grant
  (`KilnCMS.Accounts.Registrations.standing_admin?/2`). Only a standing admin
  may reject at all since #2515; this is asked again, before the erasure,
  because an erasure is the one decision that cannot be undone.
  """
  @spec standing_admin?(map() | nil, Ash.UUID.t()) :: boolean()
  def standing_admin?(actor, org_id) when is_binary(org_id),
    do: Registrations.standing_admin?(actor, org_id)

  def standing_admin?(_actor, _org_id), do: false
end
