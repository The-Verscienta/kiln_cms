defmodule KilnCMS.Accounts.RoleGrant do
  @moduledoc """
  Time-boxed capability tiers — "make this person an admin until Friday".

  A grant is two columns, carried identically by `KilnCMS.Accounts.User` (the
  platform tier) and `KilnCMS.Accounts.OrgMembership` (the per-site tier):

    * `granted_role` — the tier that applies *while the grant is live*;
    * `granted_role_expires_at` — when it stops applying.

  ## The permanent tier is never overwritten

  The obvious modelling — write the elevated tier into `role` and remember what
  to put back — needs the revert to actually happen, which makes a background
  sweep load-bearing for authorization: miss it, and a 48-hour admin is an
  admin forever. It also loses the baseline if the "put back" value is ever
  written wrong.

  So `role` keeps the person's standing tier for the whole life of the grant and
  `granted_role` shadows it. Expiry is then not an event at all — it is a
  comparison — and the worst a failed sweep can do is leave two dead columns on
  a row that already authorizes correctly. `effective_role/1` is the single
  answer, and `expression/1` is the same rule in SQL.

  ## Where the rule is applied: at the decision

  `role` on a loaded record is always the **standing** tier — the column as
  stored. Nothing rewrites it on read. Every place that decides what someone may
  do asks `effective_role/1` instead, at the moment of deciding:
  `KilnCMS.Accounts.Checks.PlatformAdmin` (the platform resources' admin check),
  `KilnCMS.Accounts.Scoping.effective_tier/2` (every org-scoped tier check, the
  console nav) and `KilnCMSWeb.LiveUserAuth.platform_admin_user?/1`.

  An earlier version folded the grant into `role` on every read instead. It
  needed a second layer anyway — a LiveView holds the actor it mounted with, so a
  folded `role` outlived the grant that put it there — and the fold itself brought
  two write hazards (Ash drops a submitted `role` equal to the folded one; a read
  with an `after_action` hook cannot run atomically) that took a context flag, a
  validation and a special case for Ash's internal reads to contain.

  Deciding at the decision also fails in the safe direction. A site that reads
  `role` directly where it should ask `effective_role/1` merely ignores a live
  grant — the grantee sees less than they were given, and says so. The fold's
  failure was the opposite: a site that trusted a folded `role` kept honouring a
  grant after it expired.

  ## Elevation only

  A grant must name a *higher* tier than the row's own (`viewer < editor <
  admin`). A "temporary demotion" is a demotion: it should be written to `role`,
  where it holds until someone changes it back, rather than expiring quietly
  into restored access nobody re-approved.
  """

  require Ash.Expr

  @tiers [:viewer, :editor, :admin]

  # Ranked low → high, so "is this an elevation" is one comparison. The order is
  # the RBAC tier order the whole codebase assumes (see the `role` constraints
  # on `User` / `OrgMembership`).
  @rank @tiers |> Enum.with_index() |> Map.new()

  @doc "The capability tiers, ranked low to high."
  @spec tiers() :: [atom()]
  def tiers, do: @tiers

  @doc """
  The tier that applies to `record` right now: `granted_role` while the grant is
  live, the row's own `role` otherwise. `nil` when that `role` is not a tier
  this release knows (`tier/1`): an unknown role grants nothing.

  Takes a `User`, an `OrgMembership`, or any map carrying the three fields — a
  bare `%{role: :admin}` system actor included, which has no grant and so answers
  its `role`.
  """
  @spec effective_role(map() | nil) :: :admin | :editor | :viewer | nil
  def effective_role(nil), do: nil

  def effective_role(record) do
    if live?(record), do: Map.get(record, :granted_role), else: tier(Map.get(record, :role))
  end

  @doc """
  `role` when it is one of `tiers/0`, `nil` otherwise.

  `role` and `granted_role` are `KilnCMS.Types.KnownAtom` columns (#3508): a
  value a newer release wrote loads as a `KilnCMS.Types.UnknownAtom`, which
  equals no tier but is not `nil` either, so `role || :none` and
  `role != :viewer` would both take it for a tier. This is the one place that
  answers: a role this release does not know is **no tier**.
  """
  @spec tier(term()) :: :admin | :editor | :viewer | nil
  def tier(role) when role in @tiers, do: role
  def tier(_unknown_or_absent), do: nil

  @doc """
  Whether `record` carries a grant that has not expired.

  Both fields must be concrete values: a record read with a narrowed `select`
  carries `%Ash.NotLoaded{}` there and is answered `false` — the standing tier,
  never the elevated one, is the safe thing to assume from missing data. A
  `granted_role` this release does not know (a `KilnCMS.Types.UnknownAtom`,
  #3508) is answered `false` for the same reason: the grant elevates to
  nothing, and the standing tier holds. `expression/1` says the same in SQL.
  """
  @spec live?(map()) :: boolean()
  def live?(record) do
    with role when role in @tiers <- Map.get(record, :granted_role),
         %DateTime{} = expires_at <- Map.get(record, :granted_role_expires_at) do
      DateTime.after?(expires_at, DateTime.utc_now())
    else
      _ -> false
    end
  end

  @doc """
  Whether `record` holds a grant, of **any** `granted_role`, whose expiry is
  still ahead: `live?/1` without asking whether this release knows the tier.

  For code that **takes a grant away** (the removal of an account's last
  membership): a grant a newer release wrote elevates nobody here (`live?/1`),
  but it would again on a release that knows it, so what ends the known grants
  ends that one too. Never for deciding what someone may do.
  """
  @spec unexpired?(map()) :: boolean()
  def unexpired?(record) do
    with role when not is_nil(role) and not is_struct(role, Ash.NotLoaded) <-
           Map.get(record, :granted_role),
         %DateTime{} = expires_at <- Map.get(record, :granted_role_expires_at) do
      DateTime.after?(expires_at, DateTime.utc_now())
    else
      _ -> false
    end
  end

  @doc """
  The standing tier a write will leave behind: the submitted `role` when the
  action carries one, the record's own `role` otherwise.

  That distinction is what lets one submit set `role` and the grant together and
  be judged against the right baseline.
  """
  @spec standing_role(Ash.Changeset.t()) :: atom() | nil
  def standing_role(%Ash.Changeset{} = changeset) do
    case Ash.Changeset.fetch_change(changeset, :role) do
      {:ok, role} -> role
      :error -> Map.get(changeset.data, :role)
    end
  end

  @doc """
  Whether `granted` outranks `standing` — the elevation rule a grant must
  satisfy. `nil` on either side is not an elevation.
  """
  @spec elevation?(atom() | nil, atom() | nil) :: boolean()
  def elevation?(granted, standing) when granted in @tiers and standing in @tiers,
    do: @rank[granted] > @rank[standing]

  def elevation?(_granted, _standing), do: false

  @doc """
  `effective_role/1` as an Ash expression over the grant columns, for the one
  place the question has to be asked of rows that were never loaded:
  `KilnCMS.Accounts.Scoping.users_with_tier/2`'s roster query.

  Written as a filter — "is the effective tier one of `tiers`" — rather than as
  a projection, because that is what the caller needs and because `if/3` over
  two enum columns reads far worse in SQL than the two-branch disjunction does.
  Splices into a larger filter with `^`, including inside an `exists/2` over
  `org_memberships` (whose columns are named identically, deliberately).
  """
  @spec expression([atom()]) :: Ash.Expr.t()
  def expression(tiers) when is_list(tiers) do
    # The two branches of `effective_role/1`, in the same order: no live grant →
    # the standing `role` decides; a live grant → `granted_role` does. An
    # expiry-less `granted_role` (which the write-time validation refuses) counts
    # as no grant, so a row that somehow holds one still authorizes as its
    # standing tier. So does a `granted_role` this release does not know
    # (#3508): `live?/1` answers `false` for it, and here it is in no list
    # of tiers, so it fails the second branch, and it passes the `not in` of
    # the first. A `role` this release does not know is in no list either.
    #
    # Only tiers this release knows are compared: anything else in `tiers`
    # (there is none today) could never match a row `effective_role/1` answers.
    tiers = Enum.filter(tiers, &(&1 in @tiers))
    no_live_grant = no_live_grant()

    # The second branch tests `is_nil` first: in SQL `NULL in (...)` is
    # `NULL`, not false, and a caller that negates this expression
    # (`not (^admin_tier)`) would drop every row it is `NULL` for. It needs no
    # `in ^@tiers` of its own, since `tiers` holds nothing else.
    Ash.Expr.expr(
      (^no_live_grant and role in ^tiers) or
        (not is_nil(granted_role) and not is_nil(granted_role_expires_at) and
           granted_role_expires_at > now() and granted_role in ^tiers)
    )
  end

  # `not live?/1`, in SQL. `is_nil` comes first, so this is never `NULL`.
  defp no_live_grant do
    Ash.Expr.expr(
      is_nil(granted_role) or is_nil(granted_role_expires_at) or
        granted_role not in ^@tiers or granted_role_expires_at <= now()
    )
  end
end
