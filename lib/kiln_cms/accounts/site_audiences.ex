defmodule KilnCMS.Accounts.SiteAudiences do
  @moduledoc """
  An account's consumer audiences on **one site**, as an admin edits them from
  `/editor/accounts` (#1646).

  What a reader may read is decided per organization by
  `KilnCMS.Accounts.Scoping.audiences/2`: a member of the site reads through that
  `KilnCMS.Accounts.OrgMembership`'s `audiences`, an account that is a member
  only of other sites reads nothing gated here, and an account with no
  memberships at all falls back to the global `User.audiences` column — the
  fallback 0.12 deprecates and 1.0 removes (#1538, #1543). The console used to
  write only that global column, which meant its checkboxes did nothing for any
  account that had a membership. This module writes the column the policy reads.

  ## An account with no membership on the site

  The first edit creates one, rather than writing the deprecated column. The
  membership's standing role is the tier the account already holds on that site,
  so gaining a membership changes what it may *read*, never what it may *author*:

    * an account with **no memberships anywhere**, on the **default org**, keeps
      its standing `User.role` (what `Scoping.effective_tier/2` gives it there);
    * anywhere else the account holds no tier (`:none`), and the membership is
      `:viewer`, the least a membership can carry.

  A live temporary role on a membership-less account is copied onto the new
  default-org membership with its expiry, because the member branch of
  `Scoping.effective_tier/2` reads the membership's grant, not the user's.

  **A membership-less account edited from another site** needs one more step. Its
  first membership anywhere turns it from *unaffiliated* into *affiliated*, and an
  affiliated account holds nothing on a site it is not a member of — so a legacy
  editor given a membership on site B would stop being an editor on the default
  site. Before creating the membership here, this carries the account onto the
  default org with `KilnCMS.Accounts.LegacyAffiliation.ensure_default_membership/2`
  — the same step billing takes before a first paid membership (#1649): a
  default-org membership with its standing role, any live temporary role and its
  current `User.audiences`.
  That write is created first and on its own, and it grants on the default org
  what the account held there before it had a membership, so if the second write
  fails nothing is lost.

  Every write goes through the membership's own actions as the caller's actor, so
  `OrgMembership`'s policies decide who may make it (platform admins today).

  ## What it reads, and what a save edits

  Two readers answer different questions, and the difference matters only for a
  registration that is waiting or was rejected (#2251, #2783):

    * `for_site/3` is what the account **reads now**. A `:pending` or `:rejected`
      membership answers `[]`, as `KilnCMS.Accounts.Scoping.audiences/2` does,
      whatever the row stores.
    * `stored/3` is what a **save edits**: the row's own `audiences` in every
      status. Audiences set on a waiting registration are kept on its row and
      take effect when it is approved.

  The console's checkboxes show `stored/3` and its note says `for_site/3`'s
  branch, and a save goes through `change/5`, which writes only the boxes the
  admin changed (#3394). Showing the "reads now" list instead left a waiting registration's
  boxes clear, so an unchanged save wrote `[]` over what the last save stored.
  """

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.LegacyAffiliation
  alias KilnCMS.CMS.Audiences
  alias KilnCMS.Types.UnknownAtom

  @typedoc """
  Where the account's audiences on a site come from — the three affiliation branches of
  `KilnCMS.Accounts.Scoping.audiences/2`.
  """
  @type source ::
          :membership | :legacy | :none | :pending | :rejected | {:unknown_status, String.t()}

  @doc """
  The audiences `user` reads on `org_id`, and which branch they come from, given
  the user's memberships (every site).

  For `:membership` and `:none`, answers what
  `KilnCMS.Accounts.Scoping.audiences/2` answers, from rows the caller already
  holds and without its per-process memo, so a page re-rendering straight after
  a save shows the save. For `:legacy` (no membership anywhere) it returns the
  `User.audiences` column: what a save — or the post-deploy
  `KilnCMS.Accounts.LegacyAudiencesWorker` — will carry onto a membership. Until
  then `Scoping` grants such an account nothing (1.0 removed the fallback, #1543).

  A membership that is not `:active` — a registration awaiting approval or
  rejected (#2251) — answers `{:pending, []}` or `{:rejected, []}`: `Scoping`
  grants nothing through it, whatever audiences the row holds. One in a status
  this release does not know (#3508) answers `{{:unknown_status, text}, []}`
  with the stored text: it isn't active either, and "awaiting approval" would be
  a guess (#4084). What the row holds, which a save edits, is `stored/3`.
  """
  @spec for_site(map(), [map()], String.t()) :: {source(), [atom()]}
  def for_site(user, memberships, org_id) when is_list(memberships) do
    case Enum.find(memberships, &(&1.organization_id == org_id)) do
      %{status: :active} = membership -> {:membership, list(membership.audiences)}
      %{status: :rejected} -> {:rejected, []}
      %{status: %UnknownAtom{value: status}} -> {{:unknown_status, status}, []}
      %{} -> {:pending, []}
      nil when memberships == [] -> {:legacy, list(Map.get(user, :audiences))}
      nil -> {:none, []}
    end
  end

  @doc """
  The audiences a save on `org_id` edits, given the user's memberships (every
  site) — what the console shows ticked.

    * A membership here, in **any** status, answers its own `audiences`: for a
      `:pending` or `:rejected` registration, what applies once it is approved.
    * No membership anywhere (`for_site/3`'s `:legacy`) answers the
      `User.audiences` column, which the first save carries onto a membership.
    * A member only of other sites (`:none`) answers `[]`.

  Unlike `for_site/3`, this is not what the account can read now.
  """
  @spec stored(map(), [map()], String.t()) :: [atom()]
  def stored(user, memberships, org_id) when is_list(memberships) do
    case Enum.find(memberships, &(&1.organization_id == org_id)) do
      %{} = membership -> list(membership.audiences)
      nil when memberships == [] -> list(Map.get(user, :audiences))
      nil -> []
    end
  end

  @doc """
  Set `user`'s audiences on `org_id` to exactly `audiences`, on the membership.

  Creates the membership when there is none (see the moduledoc). `opts` must
  carry the `:actor` the writes authorize as. Returns `{:ok, :updated}` or
  `{:ok, :created}`.
  """
  @spec set(map(), String.t(), [atom()], keyword()) ::
          {:ok, :updated | :created} | {:error, term()}
  def set(%{id: user_id} = user, org_id, audiences, opts) when is_binary(org_id) do
    # `:actor`, plus the Ash `:context` (the audit log's request context, #2241).
    _actor = Keyword.fetch!(opts, :actor)
    write_opts = Keyword.take(opts, [:actor, :context])
    audiences = normalize(audiences)

    with {:ok, memberships} <- Accounts.list_memberships_for_user(user_id, write_opts) do
      case Enum.find(memberships, &(&1.organization_id == org_id)) do
        %{} = membership ->
          update(membership, audiences, write_opts)

        nil ->
          create(
            user,
            org_id,
            audiences,
            LegacyAffiliation.unaffiliated?(memberships),
            write_opts
          )
      end
    end
  end

  @doc """
  Apply one console save to `user`'s audiences on `org_id`: tick what was
  ticked, clear what was cleared, and leave every other audience as it is now
  (#3394).

  `shown` is what the boxes showed when the page rendered and `checked` what
  they say on submit. Only the difference is written: `checked -- shown` is
  added and `shown -- checked` removed, on the membership re-read under its
  row lock (`OrgMembership.:change_audiences`), so a write committed since the
  page rendered (a second admin's save, a billing recompute, an approval) is
  kept rather than overwritten by the page's stale copy.

    * An unchanged save on an existing membership writes nothing:
      `{:ok, :unchanged}`.
    * An account with no membership on `org_id` gets one with exactly
      `checked`, as `set/4` creates it (see the moduledoc), even when nothing
      changed: saving is how the console moves the account onto the site.

  `opts` as for `set/4`. Returns `{:ok, :updated | :created | :unchanged}`.
  """
  @spec change(map(), String.t(), [atom()], [atom()], keyword()) ::
          {:ok, :updated | :created | :unchanged} | {:error, term()}
  def change(%{id: user_id} = user, org_id, shown, checked, opts) when is_binary(org_id) do
    _actor = Keyword.fetch!(opts, :actor)
    write_opts = Keyword.take(opts, [:actor, :context])
    shown = normalize(shown)
    checked = normalize(checked)

    with {:ok, memberships} <- Accounts.list_memberships_for_user(user_id, write_opts) do
      case Enum.find(memberships, &(&1.organization_id == org_id)) do
        %{} = membership ->
          apply_change(membership, checked -- shown, shown -- checked, write_opts)

        nil ->
          create(
            user,
            org_id,
            checked,
            LegacyAffiliation.unaffiliated?(memberships),
            write_opts
          )
      end
    end
  end

  defp apply_change(_membership, [] = _add, [] = _remove, _write_opts), do: {:ok, :unchanged}

  defp apply_change(membership, add, remove, write_opts) do
    with {:ok, _membership} <-
           Accounts.change_membership_audiences(
             membership,
             %{add: add, remove: remove},
             write_opts
           ),
         do: {:ok, :updated}
  end

  defp update(membership, audiences, write_opts) do
    with {:ok, _membership} <-
           Accounts.update_org_membership(membership, %{audiences: audiences}, write_opts),
         do: {:ok, :updated}
  end

  # A membership-less account on the default org: its standing role and any live
  # grant move onto the membership, so its tier there is what it was.
  defp create(user, org_id, audiences, true = _legacy?, write_opts) do
    if org_id == Accounts.default_org_id() do
      with {:ok, _membership} <-
             LegacyAffiliation.ensure_default_membership(
               user,
               [audiences: audiences] ++ console_write(write_opts)
             ),
           do: {:ok, :created}
    else
      # Carry the account onto the default org first — see "A membership-less
      # account edited from another site" in the moduledoc.
      with {:ok, _carried} <- LegacyAffiliation.ensure_default_membership(user, write_opts),
           {:ok, _membership} <- create_viewer(user, org_id, audiences, write_opts),
           do: {:ok, :created}
    end
  end

  # Already a member elsewhere: it holds no tier here, so the least one.
  defp create(user, org_id, audiences, false = _legacy?, write_opts) do
    with {:ok, _membership} <- create_viewer(user, org_id, audiences, write_opts),
         do: {:ok, :created}
  end

  # The default-site carry in `create/5` writes the audiences the admin chose,
  # not the account's own `User.audiences`, so its `audiences_changed` event
  # (#3395) is the console's grant, not a `legacy_carry`. The role it carries
  # still is one.
  defp console_write(write_opts) do
    Keyword.update(
      write_opts,
      :context,
      %{kiln_audience_via: "console"},
      &Map.put(&1, :kiln_audience_via, "console")
    )
  end

  defp create_viewer(user, org_id, audiences, write_opts) do
    Accounts.create_org_membership(
      %{organization_id: org_id, user_id: user.id, role: :viewer, audiences: audiences},
      write_opts
    )
  end

  # Only configured audiences, each once, in a stable order — the attribute's
  # constraint would refuse anything else, and a stable order keeps "nothing
  # changed" an equal write.
  defp normalize(audiences) do
    known = Audiences.all()

    audiences
    |> list()
    |> Enum.filter(&(&1 in known))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp list(value) when is_list(value), do: value
  defp list(_value), do: []
end
