defmodule KilnCMS.Accounts.UnknownAuthorityValuesTest do
  @moduledoc """
  A role, a temporary role, an audience, a membership status or an invitation
  tier a newer release wrote (#3508, part D): each column loads it as an
  `UnknownAtom`, and it grants **nothing**, in the Elixir decision
  (`RoleGrant.effective_role/1`, `KilnCMS.Accounts.Scoping`) and in its SQL
  twin (`RoleGrant.expression/1` and the rosters built on it).

  The value is a string this VM has no atom for, written as raw SQL, as the
  newer release would have stored it. With a plain `:atom` every read below
  fails, and each resource's trigger fails on every attempt.

  `async: false`: the triggers are drained in this process.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 1]

  require Ash.Query

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Changes.AnonymizeUser
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.RoleGrant
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.Accounts.User
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Types.UnknownAtom

  # A second org exists in most tests, and the console-origin refusal (ADR
  # 0093) would withhold a platform admin's writes; it has its own tests.
  @moduletag :console_host_declared
  @moduletag :capture_log

  defp unknown, do: NewerReleaseRows.unknown()
  defp unknown_atom, do: %UnknownAtom{value: unknown()}
  defp default_org, do: Accounts.default_org_id()
  defp uniq, do: System.unique_integer([:positive])
  defp in_hours(hours), do: DateTime.add(DateTime.utc_now(), hours, :hour)

  defp user!(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "uav-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp membership!(user, org_id, attrs \\ %{}) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{user_id: user.id, organization_id: org_id, role: :viewer}, attrs)
    )
  end

  defp set!(row, table, column) do
    NewerReleaseRows.triggered_column!(table, row.id, column)
    row
  end

  defp reread(%User{id: id}), do: Accounts.get_user!(id, authorize?: false)

  defp reread(%OrgMembership{} = m),
    do: Accounts.get_org_membership!(m.user_id, m.organization_id, authorize?: false)

  defp stored(table, row, column), do: NewerReleaseRows.stored_row(table, row.id)[column]

  defp roster_ids(org_id, tiers),
    do: org_id |> Scoping.users_with_tier(tiers) |> MapSet.new(& &1.id)

  # The trigger's scheduler and worker, for real. No job may fail.
  defp run!(resource, trigger) do
    log =
      capture_log(fn ->
        assert %{failure: 0, discard: 0} =
                 AshOban.schedule_and_run_triggers({resource, trigger},
                   drain_queues?: true,
                   with_recursion: true,
                   with_scheduled: true
                 )
      end)

    refute log =~ "Error occurred"
  end

  test "this VM has no atom for the value" do
    assert_raise ArgumentError, fn -> String.to_existing_atom(unknown()) end
  end

  describe "RoleGrant, on a map" do
    test "an unknown standing role is no tier" do
      record = %{role: unknown_atom(), granted_role: nil, granted_role_expires_at: nil}

      assert RoleGrant.effective_role(record) == nil
      assert RoleGrant.tier(unknown_atom()) == nil
      refute RoleGrant.elevation?(unknown_atom(), :viewer)
      refute RoleGrant.elevation?(:admin, unknown_atom())
    end

    test "an unknown live grant elevates to nothing: the standing tier holds" do
      record = %{
        role: :editor,
        granted_role: unknown_atom(),
        granted_role_expires_at: in_hours(1)
      }

      refute RoleGrant.live?(record)
      assert RoleGrant.effective_role(record) == :editor
      # ... but it is still a grant with time left, for what takes grants away.
      assert RoleGrant.unexpired?(record)
    end

    test "a known live grant still applies over an unknown standing role" do
      record = %{
        role: unknown_atom(),
        granted_role: :editor,
        granted_role_expires_at: in_hours(1)
      }

      assert RoleGrant.effective_role(record) == :editor
    end

    test "unexpired?/1 is false without a role, without an expiry, and once expired" do
      refute RoleGrant.unexpired?(%{granted_role: nil, granted_role_expires_at: in_hours(1)})
      refute RoleGrant.unexpired?(%{granted_role: :admin, granted_role_expires_at: nil})
      refute RoleGrant.unexpired?(%{granted_role: :admin, granted_role_expires_at: in_hours(-1)})

      refute RoleGrant.unexpired?(%{
               granted_role: %Ash.NotLoaded{field: :granted_role},
               granted_role_expires_at: in_hours(1)
             })
    end
  end

  describe "User.role" do
    setup do
      %{user: :admin |> user!() |> set!("users", "role") |> reread()}
    end

    test "loads as the stored text", %{user: user} do
      assert user.role == unknown_atom()
    end

    test "is no tier anywhere, in Elixir", %{user: user} do
      other = org("uav-role")

      assert Scoping.effective_tier(user, default_org()) == :none
      assert Scoping.effective_tier(user, other.id) == :none
      assert Scoping.tier_source(user, default_org()) == {:none, :legacy, user}
      refute Scoping.platform_admin?(user)
      assert Scoping.admin_org_ids(user) == []
      refute KilnCMSWeb.LiveUserAuth.platform_admin_user?(user)
    end

    test "is on no roster, in SQL", %{user: user} do
      for tiers <- [[:admin], [:editor], [:viewer], [:viewer, :editor, :admin]] do
        refute MapSet.member?(roster_ids(default_org(), tiers), user.id), inspect(tiers)
        refute Scoping.has_tier?(default_org(), user.id, tiers), inspect(tiers)
      end

      refute user.id in Enum.map(Scoping.platform_admins(), & &1.id)
    end

    test "a membership this release knows still gives its own tier", %{user: user} do
      membership!(user, default_org(), %{role: :editor})

      assert Scoping.effective_tier(user, default_org()) == :editor
      assert MapSet.member?(roster_ids(default_org(), [:editor]), user.id)
      refute MapSet.member?(roster_ids(default_org(), [:admin]), user.id)
    end

    test "the platform admin policy check refuses it", %{user: user} do
      other = user!(:editor)

      # The read is filtered: an account always reads its own row, and a
      # platform admin reads every one.
      ids = Enum.map(Accounts.list_users!(actor: user), & &1.id)
      assert user.id in ids
      refute other.id in ids
      refute Accounts.can_manage_user_access?(user, other)
    end

    test "writing a tier over it is recorded as a grant, not a demotion", %{user: user} do
      admin = user!(:admin)

      context =
        KilnCMS.Security.AuthEvents.context(Plug.Test.conn(:get, "/"), default_org())

      assert {:ok, updated} =
               Accounts.manage_user_access(user, %{role: :admin}, actor: admin, context: context)

      assert updated.role == :admin

      events =
        KilnCMS.Security.list_events!(actor: admin, tenant: default_org(), page: [limit: 200])
        |> Map.fetch!(:results)
        |> Enum.filter(&(&1.target_id == user.id and &1.type in [:role_granted, :role_revoked]))

      assert [%{type: :role_granted, metadata: metadata}] = events
      assert metadata["role"] == "admin"
      assert metadata["previous_role"] == unknown()
    end

    test "writing :viewer over it is not recorded as a grant", %{user: user} do
      admin = user!(:admin)

      context =
        KilnCMS.Security.AuthEvents.context(Plug.Test.conn(:get, "/"), default_org())

      assert {:ok, %{role: :viewer}} =
               Accounts.manage_user_access(user, %{role: :viewer}, actor: admin, context: context)

      granted =
        KilnCMS.Security.list_events!(actor: admin, tenant: default_org(), page: [limit: 200])
        |> Map.fetch!(:results)
        |> Enum.filter(&(&1.target_id == user.id and &1.type == :role_granted))

      assert granted == []
    end

    test "a member with no temporary role is still on the roster, and a site admin still is",
         %{user: _user} do
      org = org("uav-roster")
      editor = user!(:viewer)
      membership!(editor, org.id, %{role: :editor})
      site_admin = user!(:viewer)
      membership!(site_admin, org.id, %{role: :admin})

      assert MapSet.member?(roster_ids(org.id, [:editor]), editor.id)
      refute MapSet.member?(roster_ids(org.id, [:admin]), editor.id)
      assert site_admin.id in Enum.map(Scoping.site_member_admins(org.id), & &1.id)
    end

    test "input naming it is refused" do
      admin = user!(:admin)
      target = user!(:viewer)

      assert {:error, %Ash.Error.Invalid{}} =
               Accounts.manage_user_access(target, %{role: unknown()}, actor: admin)

      assert reread(target).role == :viewer
    end
  end

  describe "User.granted_role" do
    test "live and unknown: the standing role decides, in Elixir and in SQL" do
      user =
        :editor
        |> user!(%{granted_role: :admin, granted_role_expires_at: in_hours(2)})
        |> set!("users", "granted_role")
        |> reread()

      assert user.granted_role == unknown_atom()
      assert RoleGrant.effective_role(user) == :editor
      assert Scoping.effective_tier(user, default_org()) == :editor
      refute Scoping.platform_admin?(user)

      # The SQL twin: on the editor roster by its standing role, on no other.
      assert MapSet.member?(roster_ids(default_org(), [:editor]), user.id)
      refute MapSet.member?(roster_ids(default_org(), [:admin]), user.id)
      refute MapSet.member?(roster_ids(default_org(), [:viewer]), user.id)
      refute user.id in Enum.map(Scoping.platform_admins(), & &1.id)
    end

    test "expired and unknown: the hourly trigger clears it, and none of its jobs fail" do
      user =
        :viewer
        |> user!(%{granted_role: :editor, granted_role_expires_at: in_hours(-2)})
        |> set!("users", "granted_role")

      live =
        :viewer
        |> user!(%{granted_role: :editor, granted_role_expires_at: in_hours(2)})
        |> set!("users", "granted_role")

      run!(User, :expire_role_grants)

      assert stored("users", user, "granted_role") == nil
      assert stored("users", user, "granted_role_expires_at") == nil
      # One with time left is not the trigger's to clear.
      assert stored("users", live, "granted_role") == unknown()
    end

    test "the trigger runs on an account whose standing role is unknown, too" do
      user =
        :viewer
        |> user!(%{granted_role: :editor, granted_role_expires_at: in_hours(-2)})
        |> set!("users", "role")

      run!(User, :expire_role_grants)

      assert stored("users", user, "granted_role") == nil
      assert stored("users", user, "role") == unknown()
    end
  end

  describe "OrgMembership.role and .granted_role" do
    setup do
      %{org: org("uav-member")}
    end

    test "an unknown role loads, and is no tier on its site", %{org: org} do
      user = user!(:viewer)
      membership = user |> membership!(org.id, %{role: :admin}) |> set!("org_memberships", "role")

      assert reread(membership).role == unknown_atom()

      assert Scoping.effective_tier(user, org.id) == :none
      assert Scoping.membership_tier(user, org.id) == :none
      assert Scoping.standing_membership_tier(user, org.id) == :none
      assert {:none, :member, %OrgMembership{}} = Scoping.tier_source(user, org.id)
      assert Scoping.admin_org_ids(user) == []

      # SQL: on no roster of the site, and not one of its member admins.
      for tiers <- [[:admin], [:editor], [:viewer]] do
        refute MapSet.member?(roster_ids(org.id, tiers), user.id), inspect(tiers)
      end

      refute user.id in Enum.map(Scoping.site_member_admins(org.id), & &1.id)
    end

    test "an unknown live grant leaves the standing tier, in Elixir and in SQL", %{org: org} do
      user = user!(:viewer)

      user
      |> membership!(org.id, %{
        role: :editor,
        granted_role: :admin,
        granted_role_expires_at: in_hours(2)
      })
      |> set!("org_memberships", "granted_role")

      assert Scoping.effective_tier(user, org.id) == :editor
      assert Scoping.admin_org_ids(user) == []
      assert MapSet.member?(roster_ids(org.id, [:editor]), user.id)
      refute MapSet.member?(roster_ids(org.id, [:admin]), user.id)
      refute user.id in Enum.map(Scoping.site_member_admins(org.id), & &1.id)
    end

    test "the expiry trigger clears an expired unknown grant", %{org: org} do
      user = user!(:viewer)

      membership =
        user
        |> membership!(org.id, %{
          role: :viewer,
          granted_role: :editor,
          granted_role_expires_at: in_hours(-2)
        })
        |> set!("org_memberships", "granted_role")

      run!(OrgMembership, :expire_role_grants)

      assert stored("org_memberships", membership, "granted_role") == nil
    end

    test "the mention roster leaves out a row whose tier is unknown", %{org: org} do
      user = user!(:viewer)
      user |> membership!(org.id, %{role: :editor}) |> set!("org_memberships", "role")

      assert {:ok, roster} = KilnCMS.Notifications.fetch_mention_roster(org.id, "page")
      refute user.id in Enum.map(roster, & &1.id)
    end

    test "erasure takes an unknown tier away with the rest", %{org: org} do
      user = user!(:viewer)

      membership =
        user |> membership!(org.id, %{role: :editor}) |> set!("org_memberships", "role")

      granting =
        Accounts.list_org_memberships!(
          authorize?: false,
          query:
            Ash.Query.filter(OrgMembership, user_id == ^user.id and ^AnonymizeUser.granting())
        )

      assert Enum.map(granting, & &1.id) == [membership.id]

      admin = user!(:admin)
      assert {:ok, _erased} = Accounts.anonymize_user(user, actor: admin)
      assert stored("org_memberships", membership, "role") == "viewer"
    end
  end

  describe "OrgMembership.status" do
    setup do
      org = org("uav-status")
      user = user!(:viewer)

      membership =
        user
        |> membership!(org.id, %{role: :admin, audiences: [:member]})
        |> set!("org_memberships", "status")

      %{org: org, user: user, membership: membership}
    end

    test "loads as the stored text", %{membership: membership} do
      assert reread(membership).status == unknown_atom()
    end

    test "grants no tier, no audience and no scope, as a pending row does", ctx do
      %{org: org, user: user} = ctx

      assert Scoping.effective_tier(user, org.id) == :none
      assert Scoping.membership_tier(user, org.id) == :none
      assert Scoping.standing_membership_tier(user, org.id) == :none
      assert Scoping.audiences(user, org.id) == []
      refute Scoping.permitted?(user, org.id, :editable_types, "page")
      assert Scoping.editorial_read_groups(user, org.id) == []
      assert Scoping.field_grant(user, org.id, "page") == []
      assert Scoping.admin_org_ids(user) == []

      # The row still makes the account affiliated: nothing on the default site.
      assert Scoping.effective_tier(user, default_org()) == :none
    end

    test "is on no roster, in SQL", %{org: org, user: user} do
      for tiers <- [[:admin], [:editor], [:viewer]] do
        refute MapSet.member?(roster_ids(org.id, tiers), user.id), inspect(tiers)
      end

      refute user.id in Enum.map(Scoping.site_member_admins(org.id), & &1.id)
    end
  end

  describe "audiences" do
    setup do
      org = org("uav-aud")
      user = user!(:viewer)
      membership = membership!(user, org.id, %{audiences: [:member]})
      %{org: org, user: user, membership: membership}
    end

    test "an unknown audience loads, and is dropped from what the account reads", ctx do
      %{org: org, user: user, membership: membership} = ctx
      NewerReleaseRows.audiences!("org_memberships", membership.id, ["member", unknown()])

      assert reread(membership).audiences == [:member, unknown_atom()]
      assert Scoping.audiences(user, org.id) == [:member]
    end

    test "only unknown audiences: the account reads nothing gated", ctx do
      %{org: org, user: user, membership: membership} = ctx
      NewerReleaseRows.audiences!("org_memberships", membership.id)

      assert Scoping.audiences(user, org.id) == []
    end

    test "User.audiences loads too, and the expiry trigger runs on the row", %{user: user} do
      NewerReleaseRows.audiences!("users", user.id)
      Ash.Seed.update!(user, %{granted_role: :editor, granted_role_expires_at: in_hours(-2)})

      assert reread(user).audiences == [unknown_atom()]

      run!(User, :expire_role_grants)
      assert stored("users", user, "granted_role") == nil
      assert stored("users", user, "audiences") == [unknown()]
    end

    test "the console's audience change keeps only audiences this release knows", ctx do
      %{membership: membership} = ctx
      NewerReleaseRows.audiences!("org_memberships", membership.id, ["member", unknown()])

      assert KilnCMS.Accounts.Changes.ApplyAudienceChange.apply_change(
               reread(membership).audiences,
               [],
               []
             ) == [:member]
    end

    test "erasure counts a row holding only an unknown audience as granting", ctx do
      %{user: user, membership: membership} = ctx
      NewerReleaseRows.audiences!("org_memberships", membership.id)

      granting =
        Accounts.list_org_memberships!(
          authorize?: false,
          query:
            Ash.Query.filter(OrgMembership, user_id == ^user.id and ^AnonymizeUser.granting())
        )

      assert Enum.map(granting, & &1.id) == [membership.id]
    end
  end

  describe "the removal of a last membership" do
    test "demotes an unknown standing role and ends an unknown live grant" do
      org = org("uav-remove")
      admin = user!(:admin)

      user =
        user!(:editor, %{granted_role: :editor, granted_role_expires_at: in_hours(2)})
        |> set!("users", "role")
        |> set!("users", "granted_role")

      membership = membership!(user, org.id)

      assert :ok = Accounts.remove_org_membership(membership, actor: admin)

      assert stored("users", user, "role") == "viewer"
      assert stored("users", user, "granted_role") == nil
    end
  end

  describe "Invitation.role" do
    setup do
      admin = user!(:admin)
      email = "uav-invitee-#{uniq()}@example.com"

      invitation =
        Accounts.invite_to_org!(
          %{organization_id: default_org(), email: email, role: :admin},
          actor: admin
        )

      token = invitation.__metadata__.token
      NewerReleaseRows.triggered_column!("invitations", invitation.id, "role")

      %{admin: admin, email: email, invitation: invitation, token: token}
    end

    test "loads on the site's list as the stored text", ctx do
      assert [%Invitation{role: role}] =
               Accounts.list_invitations_for_org!(default_org(), actor: ctx.admin)

      assert role == unknown_atom()
    end

    test "names nothing: the token and the address find no live invitation", ctx do
      assert Invitations.peek(ctx.token) == nil

      assert {:ok, []} =
               Accounts.list_live_invitations_for_address(ctx.email, authorize?: false)
    end

    test "a confirmed account can't accept it, and gets no membership", ctx do
      invitee = user!(:viewer, %{email: ctx.email})

      assert {:error, _refused} =
               Accounts.accept_invitation_for_existing_account(ctx.token, authorize?: false)

      assert Accounts.list_memberships_for_user!(invitee.id, authorize?: false) == []
      assert Scoping.effective_tier(reread(invitee), default_org()) == :viewer
      # Still there: nothing consumed it.
      assert stored("invitations", ctx.invitation, "role") == unknown()
    end

    test "a resend that chooses no tier is refused; one that does replaces it", ctx do
      invitation = Ash.get!(Invitation, ctx.invitation.id, authorize?: false)

      assert {:error, %Ash.Error.Invalid{} = error} =
               Accounts.resend_invitation(invitation, %{}, actor: ctx.admin)

      assert Exception.message(error) =~ "not a tier this release of Kiln knows"

      assert {:ok, resent} =
               Accounts.resend_invitation(invitation, %{role: :editor}, actor: ctx.admin)

      assert resent.role == :editor
      assert %Invitation{} = Invitations.peek(resent.__metadata__.token)
    end

    test "can be revoked, and the daily prune deletes it once long expired", ctx do
      assert :ok =
               Accounts.revoke_invitation(
                 Ash.get!(Invitation, ctx.invitation.id, authorize?: false),
                 actor: ctx.admin
               )

      other =
        Accounts.invite_to_org!(
          %{organization_id: default_org(), email: "uav-old-#{uniq()}@example.com"},
          actor: ctx.admin
        )

      Ash.Seed.update!(other, %{expires_at: DateTime.add(DateTime.utc_now(), -90, :day)})
      NewerReleaseRows.triggered_column!("invitations", other.id, "role")

      run!(Invitation, :prune_expired)

      assert Ash.get(Invitation, other.id, authorize?: false, not_found_error?: false) ==
               {:ok, nil}
    end
  end

  describe "the carry of a pre-1.0 account to the default site" do
    alias KilnCMS.Accounts.LegacyAffiliation

    test "an unknown role is not carried, and not carried as a viewer" do
      user = user!(:editor) |> set!("users", "role") |> reread()

      assert {:error, %Ash.Error.Invalid{} = error} =
               LegacyAffiliation.ensure_default_membership(user, authorize?: false)

      assert Exception.message(error) =~ "is not a tier this release of Kiln knows"
      assert Accounts.list_memberships_for_user!(user.id, authorize?: false) == []
    end

    test "an unknown audience is left behind; the known ones are carried" do
      user = user!(:editor)
      NewerReleaseRows.audiences!("users", user.id, ["member", unknown()])

      assert {:ok, membership} =
               LegacyAffiliation.ensure_default_membership(reread(user), authorize?: false)

      assert membership.role == :editor
      assert membership.audiences == [:member]
    end
  end

  describe "an invitation to a site where the invitee's row has an unknown status" do
    test "is refused, and the row is left as it was" do
      org = org("uav-invite-status")
      admin = user!(:admin)
      invitee = user!(:viewer)
      membership = invitee |> membership!(org.id) |> set!("org_memberships", "status")

      invitation =
        Accounts.invite_to_org!(
          %{organization_id: org.id, email: to_string(invitee.email), role: :editor},
          actor: admin
        )

      assert {:error, :membership_status_unknown} =
               Invitations.honour(invitee, invitation, %{}, via: :sso, carry_legacy?: false)

      assert stored("org_memberships", membership, "status") == unknown()
      assert stored("org_memberships", membership, "role") == "viewer"
    end
  end

  describe "the password rules" do
    test "an unknown role meets the strictest ones" do
      user = user!(:viewer) |> set!("users", "role") |> reread()
      assert KilnCMS.Accounts.PasswordPolicy.target_tier(user, default_org()) == :admin
    end
  end

  describe "the first-run setup page" do
    test "stays closed when the only admin holds a role this release does not know" do
      # Every standing admin there is, not only this test's.
      KilnCMS.Repo.query!(
        "UPDATE users SET role = $1 WHERE role = 'admin'",
        [unknown()]
      )

      user!(:viewer) |> set!("users", "role")
      assert KilnCMS.Accounts.Bootstrap.bootstrapped?()

      KilnCMS.Repo.query!("UPDATE users SET role = 'viewer' WHERE role = $1", [unknown()])
      refute KilnCMS.Accounts.Bootstrap.bootstrapped?()
    end
  end

  describe "the invitation link's host" do
    test "only an editor or an admin is sent to the console host" do
      viewer = KilnCMSWeb.Plugs.ConsoleHost.tier_url("/auth/invite/t", nil, :viewer)

      assert KilnCMSWeb.Plugs.ConsoleHost.tier_url("/auth/invite/t", nil, unknown_atom()) ==
               viewer
    end
  end
end
