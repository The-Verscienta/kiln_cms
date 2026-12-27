defmodule KilnCMS.Accounts.SiteMembershipOnSignUpTest do
  @moduledoc """
  ADR 0118, steps 3 and 4: an account gets its membership on the site it signs
  up on, and an existing account a site's own single sign-on admits gets one
  there. Also what follows from those rows: a site admin's invitation over an
  untouched sign-up, and what a removed last membership leaves behind when the
  default site requires approval.

  `async: false`: the default site's registration setting is shared.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.Accounts.SiteSso.Admission
  alias KilnCMS.Accounts.TwoFactorRequirement
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Security
  alias KilnCMS.SiteSsoFixtures, as: F

  @moduletag :console_host_declared
  @moduletag :capture_log

  @password "registration-password-123"

  defp uniq, do: System.unique_integer([:positive])
  defp default_id, do: Accounts.default_org_id()

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "site-member-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp member!(user, org_id, role, attrs \\ %{}) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{user_id: user.id, organization_id: org_id, role: role}, attrs)
    )
  end

  defp site_admin(site) do
    admin = user(:viewer)
    member!(admin, site.id, :admin)
    admin
  end

  defp require_approval!(org_id, attrs \\ %{approval_required: true}),
    do: CMS.save_site_registration!(attrs, actor: user(:admin), tenant: org_id)

  defp register!(opts \\ []) do
    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :register,
        %{
          "email" => "sign-up-#{uniq()}@example.com",
          "password" => @password,
          "password_confirmation" => @password
        },
        opts
      )

    user
  end

  defp confirm!(user), do: Ash.Seed.update!(user, %{confirmed_at: DateTime.utc_now()})
  defp rows(user), do: Accounts.list_memberships_for_user!(user.id, authorize?: false)
  defp row(user, org_id), do: Accounts.get_org_membership!(user.id, org_id, authorize?: false)
  defp reload(user), do: Accounts.get_user!(user.id, authorize?: false)

  defp events(org_id, user, type) do
    [actor: user(:admin), tenant: org_id, page: [limit: 200]]
    |> Security.list_events!()
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == type and &1.target_id == user.id))
  end

  describe "a password sign-up on a site that needs no approval" do
    test "is a viewer there, and holds nothing on the default site" do
      site = org("sign-up")
      site_id = site.id
      user = register!(tenant: site)

      assert [
               %{
                 organization_id: ^site_id,
                 status: :active,
                 role: :viewer,
                 audiences: [],
                 created_account: true,
                 self_registered: true
               }
             ] = rows(user)

      assert Scoping.effective_tier(user, site) == :viewer
      assert Scoping.effective_tier(user, nil) == :none
    end

    test "is logged as a sign-up, not as a role somebody granted" do
      site = org("sign-up-log")
      user = register!(tenant: site)

      assert [%{metadata: %{"method" => "password"}, actor_id: nil}] =
               events(site.id, user, :member_registered)

      assert events(site.id, user, :role_granted) == []
      assert events(default_id(), user, :member_registered) == []
    end

    test "with no site named is a member of the default site" do
      default_id = default_id()
      assert [%{organization_id: ^default_id, status: :active}] = rows(register!())
    end
  end

  describe "the system-only writes" do
    test "no person may reach them, a platform admin included" do
      site = org("system-only")
      person = user(:viewer)
      attrs = %{organization_id: site.id, user_id: person.id}

      for actor <- [user(:admin), site_admin(site), person, nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.register_member(Map.put(attrs, :method, :password), actor: actor)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.keep_removed_membership(attrs, actor: actor)
      end

      assert rows(person) == []
    end
  end

  describe "a site admin's invitation to someone who signed up" do
    setup do
      site = org("invite-sign-up")
      %{site: site, admin: site_admin(site), person: confirm!(register!(tenant: site))}
    end

    defp invite_and_accept(ctx) do
      {:ok, invitation} =
        Accounts.invite_to_org(
          %{organization_id: ctx.site.id, email: to_string(ctx.person.email), role: :editor},
          actor: ctx.admin,
          tenant: ctx.site
        )

      Accounts.accept_invitation_for_existing_account(invitation.__metadata__.token,
        authorize?: false
      )
    end

    test "raises them, once: the row is an admin's decision afterwards", ctx do
      assert {:ok, %{role: :editor}} = invite_and_accept(ctx)
      assert %{role: :editor, self_registered: false} = row(ctx.person, ctx.site.id)

      # A platform admin puts them back; the site admin's link can't undo it.
      Accounts.update_org_membership!(row(ctx.person, ctx.site.id), %{role: :viewer},
        actor: user(:admin)
      )

      assert {:ok, %{outcome: :already_member, role: :viewer}} = invite_and_accept(ctx)
      assert row(ctx.person, ctx.site.id).role == :viewer
    end

    test "still raises them after an edit of their audiences alone", ctx do
      Accounts.update_org_membership!(row(ctx.person, ctx.site.id), %{audiences: [:member]},
        authorize?: false
      )

      assert row(ctx.person, ctx.site.id).self_registered
      assert {:ok, %{role: :editor}} = invite_and_accept(ctx)
      assert row(ctx.person, ctx.site.id).audiences == [:member]
    end

    test "does not raise them after a platform admin gave them a temporary tier", ctx do
      Accounts.grant_membership_temporary_role!(
        row(ctx.person, ctx.site.id),
        %{granted_role: :editor, granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)},
        actor: user(:admin)
      )

      refute row(ctx.person, ctx.site.id).self_registered
      assert {:ok, %{outcome: :already_member}} = invite_and_accept(ctx)
      assert row(ctx.person, ctx.site.id).role == :viewer
    end

    test "the raise judges the stored row, not the one the caller read", ctx do
      stale = row(ctx.person, ctx.site.id)
      Ash.Seed.update!(stale, %{self_registered: false})

      assert {:error, error} =
               Accounts.raise_membership_role_by_invitation(
                 stale,
                 %{role: :editor, self_registered_only?: true},
                 actor: KilnCMS.SystemActor.new(:invitations)
               )

      assert KilnCMS.Accounts.Errors.InvitationRefused.in?(error, :not_higher)
      assert row(ctx.person, ctx.site.id).role == :viewer
    end
  end

  describe "removing a last membership while the default site requires approval" do
    setup do
      require_approval!(default_id())
      %{site: org("keep-removed"), admin: user(:admin)}
    end

    test "leaves a rejected row that holds nothing on either site", ctx do
      person = user(:editor)
      member!(person, ctx.site.id, :editor, %{audiences: [:member]})
      assert :ok = Accounts.remove_org_membership(row(person, ctx.site.id), actor: ctx.admin)

      person = reload(person)
      assert person.role == :viewer
      assert [%{status: :rejected, role: :viewer, audiences: []} = kept] = rows(person)
      assert kept.organization_id == ctx.site.id
      assert kept.decided_at
      assert Scoping.effective_tier(person, ctx.site) == :none
      assert Scoping.effective_tier(person, nil) == :none

      # Only the removal is logged; nobody rejected a registration.
      assert Enum.any?(
               events(ctx.site.id, person, :role_revoked),
               &(&1.metadata["change"] == "removed")
             )

      assert events(ctx.site.id, person, :registration_rejected) == []

      # The way back is the queue's.
      assert {:ok, %{status: :active}} =
               Accounts.approve_registration(kept, %{}, actor: site_admin(ctx.site))
    end

    test "leaves nothing while they still belong to another site", ctx do
      person = user(:viewer)
      other = org("keep-removed-other")
      member!(person, other.id, :viewer)
      member!(person, ctx.site.id, :viewer)

      assert :ok = Accounts.remove_org_membership(row(person, ctx.site.id), actor: ctx.admin)
      assert [%{status: :active}] = rows(person)
    end

    test "leaves nothing for a platform admin", ctx do
      person = user(:admin)
      member!(person, ctx.site.id, :admin)
      assert :ok = Accounts.remove_org_membership(row(person, ctx.site.id), actor: ctx.admin)
      assert rows(person) == []
    end

    test "leaves nothing when the default site is open", ctx do
      require_approval!(default_id(), %{approval_required: false})
      person = user(:viewer)
      member!(person, ctx.site.id, :viewer)
      assert :ok = Accounts.remove_org_membership(row(person, ctx.site.id), actor: ctx.admin)
      assert rows(person) == []
    end

    test "counts an unreadable setting as requiring approval", ctx do
      require_approval!(default_id(), %{approval_required: false})
      person = user(:viewer)
      membership = member!(person, ctx.site.id, :viewer)

      KilnCMS.OrgSettings.with_actor(nil, fn ->
        assert :ok = Accounts.remove_org_membership(membership, actor: ctx.admin)
      end)

      assert [%{status: :rejected}] = rows(person)
    end
  end

  describe "an existing account through a site's own single sign-on" do
    setup do
      site = org("sso-join")
      domain = F.unique_domain("sso-join")
      F.provider!(site)
      F.domain!(site, domain, verified: true)
      %{site: site, domain: domain}
    end

    defp admit(org_id, person),
      do:
        Admission.admit(org_id, %{
          "email" => to_string(person.email),
          "email_verified" => true,
          "sub" => "s-1"
        })

    test "becomes a viewer of the site, once", ctx do
      person = user(:viewer, %{email: "joins@#{ctx.domain}"})
      assert {:ok, _} = admit(ctx.site.id, person)
      assert {:ok, _} = admit(ctx.site.id, person)

      assert [%{status: :active, role: :viewer, created_account: false, self_registered: true}] =
               rows(person)

      assert [%{metadata: %{"method" => "site_sso"}}] =
               events(ctx.site.id, person, :member_registered)
    end

    test "waits for approval when the site asks for it", ctx do
      require_approval!(ctx.site.id, %{approval_for_site_sso: true})
      person = user(:viewer, %{email: "waits@#{ctx.domain}"})

      assert {:ok, _} = admit(ctx.site.id, person)
      assert [%{status: :pending, created_account: false}] = rows(person)
      assert Scoping.effective_tier(person, ctx.site) == :none
    end

    test "stays rejected when it was rejected", ctx do
      person = user(:viewer, %{email: "rejected@#{ctx.domain}"})
      member!(person, ctx.site.id, :viewer, %{status: :rejected})
      assert {:ok, _} = admit(ctx.site.id, person)
      assert [%{status: :rejected}] = rows(person)
    end

    test "is refused, and joins nothing, when the setting can't be read", ctx do
      person = user(:viewer, %{email: "unreadable@#{ctx.domain}"})

      KilnCMS.OrgSettings.with_actor(nil, fn ->
        assert {:error, :registration_settings_unavailable} = admit(ctx.site.id, person)
      end)

      assert rows(person) == []
    end

    test "with account-wide audiences gets no row on a site that isn't the default", ctx do
      person = user(:viewer, %{email: "audiences@#{ctx.domain}", audiences: [:member]})
      assert {:ok, _} = admit(ctx.site.id, person)
      assert rows(person) == []
    end

    test "keeps its start on the default site, so a grace period does not restart" do
      domain = F.unique_domain("sso-default")
      F.domain!(Accounts.default_org(), domain, verified: true)
      long_ago = DateTime.add(DateTime.utc_now(), -90 * 86_400)

      policy = %TwoFactorRequirement.Policy{
        required_for: :everyone,
        grace_days: 7,
        since: %{admin: long_ago, editor: long_ago, viewer: long_ago}
      }

      for role <- [:viewer, :editor] do
        person = user(role, %{email: "#{role}@#{domain}", inserted_at: long_ago})
        assert {:enforced, _} = TwoFactorRequirement.status(person, default_id(), policy: policy)

        assert {:ok, _} = admit(default_id(), person)

        assert [%{status: :active, role: ^role}] = rows(person)
        assert {:enforced, _} = TwoFactorRequirement.status(person, default_id(), policy: policy)
      end
    end
  end
end
