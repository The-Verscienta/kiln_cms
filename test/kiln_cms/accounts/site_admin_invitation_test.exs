defmodule KilnCMS.Accounts.SiteAdminInvitationTest do
  @moduledoc """
  Site admins invite people to their own site (#2451,
  `KilnCMS.Accounts.Checks.SiteAdminOfInvitationOrg`): a standing admin of the
  site, asking with that site as the request's tenant, at editor or viewer
  tier with no custom role. Everyone else is refused: another site's admin
  from either host, editors, viewers, anonymous callers, a temporary site
  admin, a standing site admin who is a temporary platform admin. A site
  admin's add-or-invite only ever invites and answers the same whatever the
  address holds; their invitation never raises an existing member; a
  suppressed address is refused without the reason.

  Two organizations exist here, so the console-origin refusal is on unless a
  test declares the console host (ADR 0093): a platform admin's power is
  withheld, and only the site-admin branch can admit anyone.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Checks.SiteAdminOfInvitationOrg
  alias KilnCMS.Accounts.Errors.InvitationRefused
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User

  @moduletag :capture_log

  defp uniq, do: System.unique_integer([:positive])
  defp address, do: "sai-#{uniq()}@example.com"

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: address(),
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp member!(user, org, role, attrs \\ %{}) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{organization_id: org.id, user_id: user.id, role: role}, attrs)
    )

    user
  end

  defp site_admin(org), do: member!(user(:viewer), org, :admin)

  # A row as a platform admin would have sent it, written directly so the
  # console-origin refusal has no say in setting it up.
  defp seed_invitation(org, attrs \\ %{}) do
    Ash.Seed.seed!(
      Invitation,
      Map.merge(
        %{
          organization_id: org.id,
          email: address(),
          role: :editor,
          token_hash: Invitations.hash(Invitations.generate_token()),
          expires_at: Invitations.expiry(),
          last_sent_at: DateTime.utc_now(),
          sent_count: 1
        },
        attrs
      )
    )
  end

  defp custom_role(org),
    do: Ash.Seed.seed!(KilnCMS.Accounts.Role, %{organization_id: org.id, name: "Role #{uniq()}"})

  defp invite(actor, org, attrs \\ %{}, opts \\ []) do
    Accounts.invite_to_org(
      Map.merge(%{organization_id: org.id, email: address(), role: :editor}, attrs),
      Keyword.merge([actor: actor, tenant: org], opts)
    )
  end

  defp add_or_invite(actor, org, attrs, opts \\ []) do
    Accounts.add_or_invite_member(
      Map.merge(%{organization_id: org.id, role: :editor}, attrs),
      Keyword.merge([actor: actor, tenant: org], opts)
    )
  end

  setup do
    site = org("sai-a")
    %{site: site, other: org("sai-b"), admin: site_admin(site)}
  end

  describe "a standing site admin, on their own site's host" do
    test "invites at editor and at viewer; the row names them as the sender", ctx do
      for tier <- [:editor, :viewer] do
        assert {:ok, %Invitation{} = invitation} = invite(ctx.admin, ctx.site, %{role: tier})
        assert invitation.role == tier
        assert invitation.invited_by_id == ctx.admin.id
        assert Invitations.peek(invitation.__metadata__.token).id == invitation.id
      end
    end

    test "lists, resends and revokes the site's invitations below admin, whoever sent them",
         ctx do
      platform_sent = seed_invitation(ctx.site, %{invited_by_id: user(:admin).id})

      assert {:ok, [listed]} =
               Accounts.list_invitations_for_org(ctx.site.id, actor: ctx.admin, tenant: ctx.site)

      assert listed.id == platform_sent.id

      assert {:ok, resent} =
               Accounts.resend_invitation(platform_sent, %{role: :viewer},
                 actor: ctx.admin,
                 tenant: ctx.site
               )

      assert resent.role == :viewer
      assert resent.invited_by_id == ctx.admin.id

      assert :ok = Accounts.revoke_invitation(resent, actor: ctx.admin, tenant: ctx.site)

      assert {:ok, []} =
               Accounts.list_invitations(authorize?: false, query: [filter: [id: resent.id]])
    end

    test "is refused an admin-tier invitation and a custom role", ctx do
      assert {:error, %Ash.Error.Forbidden{}} = invite(ctx.admin, ctx.site, %{role: :admin})

      # Refused before the policies: `RoleBelongsToOrg` reads the role as the
      # actor, and custom roles are a platform admin's to read.
      assert {:error, error} = invite(ctx.admin, ctx.site, %{role_id: custom_role(ctx.site).id})
      assert refused?(error)

      assert {:ok, []} =
               Accounts.list_invitations(
                 authorize?: false,
                 query: [filter: [organization_id: ctx.site.id]]
               )
    end

    test "is refused without the request's tenant", ctx do
      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.invite_to_org(
                 %{organization_id: ctx.site.id, email: address(), role: :editor},
                 actor: ctx.admin
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.list_invitations_for_org(ctx.site.id,
                 actor: ctx.admin,
                 authorize_with: :error
               )
    end

    test "cannot reach the system-only actions", ctx do
      invitation = seed_invitation(ctx.site)
      opts = [actor: ctx.admin, tenant: ctx.site]

      assert {:error, %Ash.Error.Forbidden{}} = Accounts.retire_invitation(invitation, opts)

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.prune_expired_invitations(invitation, opts)

      assert {:error, %Ash.Error.Forbidden{}} = Accounts.consume_invitation(invitation, opts)

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.list_invitations(Keyword.put(opts, :authorize_with, :error))
    end
  end

  describe "resend and revoke: the cap checks the row and the new values" do
    test "a row at admin tier is refused", ctx do
      row = seed_invitation(ctx.site, %{role: :admin})
      assert_refused_resend_and_revoke(ctx, row, %{role: :editor})
    end

    test "resending a row up to admin tier is refused", ctx do
      row = seed_invitation(ctx.site, %{role: :editor})

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.resend_invitation(row, %{role: :admin},
                 actor: ctx.admin,
                 tenant: ctx.site
               )

      assert reread(row).role == :editor
    end

    test "a row carrying a custom role is refused", ctx do
      row = seed_invitation(ctx.site, %{role: :editor, role_id: custom_role(ctx.site).id})
      assert_refused_resend_and_revoke(ctx, row, %{role_id: nil})
    end

    test "resending a row with a custom role added is refused", ctx do
      row = seed_invitation(ctx.site, %{role: :editor})

      assert {:error, error} =
               Accounts.resend_invitation(row, %{role_id: custom_role(ctx.site).id},
                 actor: ctx.admin,
                 tenant: ctx.site
               )

      assert refused?(error)
      assert reread(row).role_id == nil
      assert reread(row).token_hash == row.token_hash
    end
  end

  describe "resend and revoke: the cap is judged on the stored row, not the struct passed" do
    # The Registrations page holds the rows it read at mount. A platform admin
    # re-inviting the address at admin resends the same row, so the struct the
    # site admin clicks on still says editor.
    setup ctx do
      stale = seed_invitation(ctx.site, %{invited_by_id: user(:admin).id})
      %{stale: stale}
    end

    test "a row raised to admin behind the struct is neither resent nor revoked", ctx do
      Ash.Seed.update!(ctx.stale, %{role: :admin})
      assert_refused_on_stale_struct(ctx)
      assert reread(ctx.stale).role == :admin
    end

    test "a row given a custom role behind the struct is neither resent nor revoked", ctx do
      Ash.Seed.update!(ctx.stale, %{role_id: custom_role(ctx.site).id})
      assert_refused_on_stale_struct(ctx)
      refute is_nil(reread(ctx.stale).role_id)
    end

    test "a row still below admin is resent and revoked from the struct", ctx do
      opts = [actor: ctx.admin, tenant: ctx.site]

      assert {:ok, resent} = Accounts.resend_invitation(ctx.stale, %{}, opts)
      assert resent.role == :editor
      assert :ok = Accounts.revoke_invitation(ctx.stale, opts)
    end

    @tag :console_host_declared
    test "a platform admin may, and the events record the stored row's role", ctx do
      platform_admin = user(:admin)
      Ash.Seed.update!(ctx.stale, %{role: :admin})
      opts = [actor: platform_admin, tenant: ctx.site]

      assert {:ok, resent} = Accounts.resend_invitation(ctx.stale, %{}, opts)
      assert resent.role == :admin
      assert :ok = Accounts.revoke_invitation(ctx.stale, opts)

      events =
        KilnCMS.Security.list_events!(
          actor: platform_admin,
          tenant: ctx.site.id,
          page: [limit: 50]
        )
        |> then(fn
          %{results: results} -> results
          list -> list
        end)

      assert [%{metadata: %{"role" => "admin", "resent" => true}}] =
               Enum.filter(events, &(&1.type == :member_invited))

      assert [%{metadata: %{"role" => "admin"}}] =
               Enum.filter(events, &(&1.type == :invitation_revoked))
    end
  end

  defp assert_refused_on_stale_struct(ctx) do
    opts = [actor: ctx.admin, tenant: ctx.site]

    for attrs <- [%{}, %{role: :viewer}] do
      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.resend_invitation(ctx.stale, attrs, opts)
    end

    assert {:error, %Ash.Error.Forbidden{}} = Accounts.revoke_invitation(ctx.stale, opts)

    fresh = reread(ctx.stale)
    assert fresh.token_hash == ctx.stale.token_hash
    assert fresh.invited_by_id == ctx.stale.invited_by_id
    assert fresh.sent_count == ctx.stale.sent_count
  end

  describe "the check's cap on a resend, on its own" do
    # `RoleBelongsToOrg` refuses a site admin's new `role_id` before the
    # policies run, so the check's own branch for it is pinned here directly,
    # with the other three.
    test "matches only when both the row and the new values are below admin with no custom role",
         ctx do
      role_id = custom_role(ctx.site).id
      plain = seed_invitation(ctx.site, %{role: :editor})

      cases = [
        {plain, %{}, true},
        {plain, %{role: :viewer}, true},
        {seed_invitation(ctx.site, %{role: :admin}), %{role: :editor}, false},
        {plain, %{role: :admin}, false},
        {seed_invitation(ctx.site, %{role: :editor, role_id: role_id}), %{role_id: nil}, false},
        {plain, %{role_id: role_id}, false}
      ]

      for {row, attrs, expected} <- cases do
        changeset =
          row
          |> Ash.Changeset.new()
          |> Ash.Changeset.set_tenant(ctx.site)
          |> Ash.Changeset.change_attributes(attrs)
          |> Map.put(:action_type, :update)

        action = Ash.Resource.Info.action(Invitation, :resend)

        assert SiteAdminOfInvitationOrg.match?(
                 ctx.admin,
                 %{subject: changeset, action: action},
                 []
               ) == expected,
               "#{inspect(row.role)}/#{inspect(row.role_id)} + #{inspect(attrs)}"
      end
    end
  end

  # Either the policy's refusal or, for a custom role, `RoleBelongsToOrg`'s
  # (it reads the role as the actor, before the policies run).
  defp refused?(%Ash.Error.Forbidden{}), do: true

  defp refused?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%{field: :role_id}, &1))

  defp refused?(_other), do: false

  defp assert_refused_resend_and_revoke(ctx, row, resend_attrs) do
    opts = [actor: ctx.admin, tenant: ctx.site]

    assert {:error, %Ash.Error.Forbidden{}} = Accounts.resend_invitation(row, resend_attrs, opts)
    assert {:error, %Ash.Error.Forbidden{}} = Accounts.revoke_invitation(row, opts)
    assert reread(row).token_hash == row.token_hash
  end

  defp reread(row) do
    # authorize?: false — the test's own read-back of the row it seeded.
    {:ok, [fresh]} = Accounts.list_invitations(authorize?: false, query: [filter: [id: row.id]])
    fresh
  end

  describe "refused actors" do
    test "another site's admin, on their own host and on this site's host", ctx do
      other_admin = site_admin(ctx.other)
      row = seed_invitation(ctx.site)

      for tenant <- [ctx.other, ctx.site] do
        assert_refused_everything(other_admin, ctx.site, tenant, row)
      end
    end

    test "this site's admin acting from another site's host", ctx do
      # A script on site B's pages, driving a visiting admin of A, reaches
      # nothing on A: the tenant must be A.
      member!(ctx.admin, ctx.other, :viewer)
      row = seed_invitation(ctx.site)
      assert_refused_everything(ctx.admin, ctx.site, ctx.other, row)
    end

    for role <- [:editor, :viewer] do
      test "a site #{role}", ctx do
        actor = member!(user(:viewer), ctx.site, unquote(role))
        assert_refused_everything(actor, ctx.site, ctx.site, seed_invitation(ctx.site))
      end
    end

    test "anonymous callers", ctx do
      assert_refused_everything(nil, ctx.site, ctx.site, seed_invitation(ctx.site))
    end

    test "a site admin by a temporary grant only", ctx do
      temporary =
        member!(user(:viewer), ctx.site, :editor, %{
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        })

      assert_refused_everything(temporary, ctx.site, ctx.site, seed_invitation(ctx.site))
    end

    @tag :console_host_declared
    test "a standing site admin who is a temporary platform admin cannot invite or resend",
         ctx do
      # The platform bypass admits a temporary platform admin, and
      # `StandingAdminOnly` then refuses them: an accepted invitation would
      # outlast the grant. Failing closed, even on a site they stand admin of.
      actor =
        member!(
          user(:viewer, %{
            granted_role: :admin,
            granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
          }),
          ctx.site,
          :admin
        )

      assert {:error, %Ash.Error.Invalid{}} = invite(actor, ctx.site)

      assert {:error, %Ash.Error.Invalid{}} =
               add_or_invite(actor, ctx.site, %{email: address()})

      assert {:error, %Ash.Error.Invalid{}} =
               Accounts.resend_invitation(seed_invitation(ctx.site), %{},
                 actor: actor,
                 tenant: ctx.site
               )
    end
  end

  defp assert_refused_everything(actor, site, tenant, row) do
    opts = [actor: actor, tenant: tenant]

    assert {:error, %Ash.Error.Forbidden{}} =
             Accounts.invite_to_org(
               %{organization_id: site.id, email: address(), role: :viewer},
               opts
             )

    assert {:error, %Ash.Error.Forbidden{}} =
             Accounts.add_or_invite_member(
               %{organization_id: site.id, email: address(), role: :viewer},
               opts
             )

    assert {:error, %Ash.Error.Forbidden{}} = Accounts.resend_invitation(row, %{}, opts)
    assert {:error, %Ash.Error.Forbidden{}} = Accounts.revoke_invitation(row, opts)

    assert {:error, %Ash.Error.Forbidden{}} =
             Accounts.list_invitations_for_org(
               site.id,
               Keyword.put(opts, :authorize_with, :error)
             )

    assert reread(row).token_hash == row.token_hash
  end

  describe "the shared console origin" do
    test "withholds a platform admin's power, but not a standing site admin's", ctx do
      platform = user(:admin)
      assert {:error, %Ash.Error.Forbidden{}} = invite(platform, ctx.site)

      # The same platform admin, standing admin of this site, on its host.
      member!(platform, ctx.site, :admin)
      assert {:ok, %Invitation{} = invitation} = invite(platform, ctx.site)
      assert invitation.invited_by_id == platform.id

      # …and only there.
      assert {:error, %Ash.Error.Forbidden{}} = invite(platform, ctx.other)
      assert {:error, %Ash.Error.Forbidden{}} = invite(platform, ctx.site, %{}, tenant: ctx.other)
    end
  end

  describe "a site admin's add or invite" do
    test "invites every address, and answers alike whatever the address holds", ctx do
      confirmed = user(:viewer)
      member = member!(user(:viewer), ctx.site, :viewer)
      applicant = member!(user(:viewer), ctx.site, :viewer, %{status: :pending})

      for email <- [address(), confirmed.email, member.email, applicant.email] do
        assert {:ok, result} = add_or_invite(ctx.admin, ctx.site, %{email: to_string(email)})
        assert result |> Map.keys() |> Enum.sort() == [:invitation, :outcome]
        assert result.outcome == :invited
        assert result.invitation.invited_by_id == ctx.admin.id
      end

      # Nothing added, nothing approved.
      assert {:ok, nil} =
               Accounts.get_org_membership(confirmed.id, ctx.site.id,
                 authorize?: false,
                 not_found_error?: false
               )

      assert Accounts.get_org_membership!(applicant.id, ctx.site.id, authorize?: false).status ==
               :pending
    end

    test "resends an expired invitation and reports a live one", ctx do
      email = address()
      {:ok, %{outcome: :invited}} = add_or_invite(ctx.admin, ctx.site, %{email: email})

      assert {:error, error} = add_or_invite(ctx.admin, ctx.site, %{email: email})
      assert InvitationRefused.in?(error, :already_invited)

      [row] = Accounts.list_invitations_for_org!(ctx.site.id, actor: ctx.admin, tenant: ctx.site)
      Ash.Seed.update!(row, %{expires_at: DateTime.add(DateTime.utc_now(), -1, :day)})

      assert {:ok, %{outcome: :reinvited}} = add_or_invite(ctx.admin, ctx.site, %{email: email})
    end

    test "is refused at admin tier and with a custom role", ctx do
      assert {:error, %Ash.Error.Forbidden{}} =
               add_or_invite(ctx.admin, ctx.site, %{email: address(), role: :admin})

      assert {:error, %Ash.Error.Forbidden{}} =
               add_or_invite(ctx.admin, ctx.site, %{
                 email: address(),
                 role_id: custom_role(ctx.site).id
               })

      assert {:ok, []} =
               Accounts.list_invitations(
                 authorize?: false,
                 query: [filter: [organization_id: ctx.site.id]]
               )
    end

    test "a suppressed address is refused without saying why", ctx do
      email = address()
      Ash.Seed.seed!(KilnCMS.Mail.SuppressedRecipient, %{email: email})

      assert {:error, error} = add_or_invite(ctx.admin, ctx.site, %{email: email})
      assert InvitationRefused.in?(error, :undeliverable)
      refute InvitationRefused.in?(error, :suppressed)
      refute Exception.message(error) =~ "suppression"
    end

    @tag :console_host_declared
    test "a platform admin is still told the address is suppressed", ctx do
      email = address()
      Ash.Seed.seed!(KilnCMS.Mail.SuppressedRecipient, %{email: email})

      assert {:error, error} = invite(user(:admin), ctx.site, %{email: email})
      assert InvitationRefused.in?(error, :suppressed)
    end
  end

  describe "accepting a site admin's invitation" do
    defp accept(invitation),
      do:
        Accounts.accept_invitation_for_existing_account(invitation.__metadata__.token,
          authorize?: false
        )

    test "never raises an existing member", ctx do
      member = member!(user(:viewer), ctx.site, :viewer)
      {:ok, invitation} = invite(ctx.admin, ctx.site, %{email: to_string(member.email)})

      assert {:ok, %{outcome: :already_member, role: :viewer}} = accept(invitation)

      assert Accounts.get_org_membership!(member.id, ctx.site.id, authorize?: false).role ==
               :viewer

      assert Invitations.peek(invitation.__metadata__.token) == nil
    end

    test "an invitation whose sender is gone does not raise either", ctx do
      member = member!(user(:viewer), ctx.site, :viewer)
      token = Invitations.generate_token()

      seed_invitation(ctx.site, %{
        email: to_string(member.email),
        token_hash: Invitations.hash(token)
      })

      assert {:ok, %{outcome: :already_member, role: :viewer}} =
               Accounts.accept_invitation_for_existing_account(token, authorize?: false)
    end

    @tag :console_host_declared
    test "a standing platform admin's invitation still raises", ctx do
      member = member!(user(:viewer), ctx.site, :viewer)
      {:ok, invitation} = invite(user(:admin), ctx.site, %{email: to_string(member.email)})

      assert {:ok, %{outcome: :raised, role: :editor}} = accept(invitation)
    end

    test "joins an address with no membership at the invited tier", ctx do
      joiner = user(:viewer)
      {:ok, invitation} = invite(ctx.admin, ctx.site, %{email: to_string(joiner.email)})

      assert {:ok, %{outcome: :joined, role: :editor}} = accept(invitation)
    end
  end
end

defmodule KilnCMS.Accounts.SiteAdminInvitationBudgetTest do
  @moduledoc """
  The per-sender invitation budget (#2451): one person may send only so many
  invitations in the mail window, whatever the addresses. And the per-address
  budgets a site admin's sends spend: a refused caller charges none of them,
  and a platform admin whose power the shared console origin withholds spends
  the site's share like the site admin they act as.

  `async: false`: it narrows `KilnCMS.Accounts.AccountThrottle`'s
  `invitation_sender_budget` (and the per-address budgets) with
  `Application.put_env`, which every concurrent test would see.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.Errors.InvitationRefused
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User

  @moduletag :capture_log

  setup do
    original = Application.get_env(:kiln_cms, AccountThrottle, [])

    Application.put_env(
      :kiln_cms,
      AccountThrottle,
      Keyword.put(original, :invitation_sender_budget, 2)
    )

    on_exit(fn -> Application.put_env(:kiln_cms, AccountThrottle, original) end)
  end

  test "the third invitation in the window is refused by name, to any address" do
    site = org("sai-budget")

    admin =
      Ash.Seed.seed!(User, %{
        email: "sai-budget-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    Ash.Seed.seed!(OrgMembership, %{organization_id: site.id, user_id: admin.id, role: :admin})
    on_exit(fn -> AccountThrottle.forget_invitation_sender(admin.id) end)

    invite = fn ->
      Accounts.add_or_invite_member(
        %{
          organization_id: site.id,
          email: "sai-budget-to-#{System.unique_integer([:positive])}@example.com",
          role: :viewer
        },
        actor: admin,
        tenant: site
      )
    end

    assert {:ok, %{outcome: :invited}} = invite.()
    assert {:ok, %{outcome: :invited}} = invite.()
    assert {:error, error} = invite.()
    assert InvitationRefused.in?(error, :sender_budget)
  end

  describe "the per-address budgets" do
    # Each site's share of an address is 2, the ceiling across sites 4. Three
    # sends per person, so a third send to one address meets the address's
    # budget rather than the sender's.
    setup do
      config = Application.get_env(:kiln_cms, AccountThrottle, [])

      Application.put_env(
        :kiln_cms,
        AccountThrottle,
        Keyword.merge(config,
          mail_budget: 2,
          invitation_site_mail_budget: 2,
          invitation_tenant_ceiling: 4,
          invitation_sender_budget: 3
        )
      )

      # A test fills a window and expects the next send refused.
      KilnCMS.ChallengeFixtures.pin_windows!([:mail])
    end

    defp uniq, do: System.unique_integer([:positive])

    defp budget_user(role, attrs \\ %{}) do
      Ash.Seed.seed!(
        User,
        Map.merge(
          %{
            email: "sai-addr-#{uniq()}@example.com",
            hashed_password: Bcrypt.hash_pwd_salt("password123456"),
            confirmed_at: DateTime.utc_now(),
            role: role
          },
          attrs
        )
      )
    end

    defp budget_member(user, site, role, attrs \\ %{}) do
      Ash.Seed.seed!(
        OrgMembership,
        Map.merge(%{organization_id: site.id, user_id: user.id, role: role}, attrs)
      )

      on_exit(fn -> AccountThrottle.forget_invitation_sender(user.id) end)
      user
    end

    defp budget_address(site_ids) do
      email = "sai-addr-to-#{uniq()}@example.com"

      on_exit(fn ->
        AccountThrottle.reset(email)
        Enum.each(site_ids, &AccountThrottle.forget_site_invitation(&1, email))
      end)

      email
    end

    defp invite_as(actor, site, email, tenant \\ nil),
      do:
        Accounts.invite_to_org(%{organization_id: site.id, email: email, role: :viewer},
          actor: actor,
          tenant: tenant || site
        )

    test "another site's admin is refused, and charges neither budget" do
      [a, b] = [org("sai-addr-a"), org("sai-addr-b")]
      admin_a = budget_member(budget_user(:viewer), a, :admin)
      admin_b = budget_member(budget_user(:viewer), b, :admin)
      email = budget_address([a.id, b.id])

      for tenant <- [a, b], _ <- 1..3 do
        assert {:error, %Ash.Error.Forbidden{}} = invite_as(admin_a, b, email, tenant)
      end

      # b's whole share of the address is still there…
      assert {:ok, invitation} = invite_as(admin_b, b, email)

      assert {:ok, resent} =
               Accounts.resend_invitation(invitation, %{}, actor: admin_b, tenant: b)

      assert {:error, error} = Accounts.resend_invitation(resent, %{}, actor: admin_b, tenant: b)
      assert InvitationRefused.in?(error, :mail_budget)

      # …and so is a's whole sender budget.
      for _ <- 1..3, do: assert({:ok, _invited} = invite_as(admin_a, a, budget_address([a.id])))
    end

    test "a site editor, viewer, temporary admin or anonymous caller charges nothing" do
      site = org("sai-addr-refused")
      admin = budget_member(budget_user(:viewer), site, :admin)
      email = budget_address([site.id])

      row =
        Ash.Seed.seed!(Invitation, %{
          organization_id: site.id,
          email: email,
          role: :viewer,
          token_hash: Invitations.hash(Invitations.generate_token()),
          expires_at: Invitations.expiry(),
          last_sent_at: DateTime.utc_now(),
          sent_count: 1
        })

      temporary =
        budget_member(budget_user(:viewer), site, :editor, %{
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        })

      refused = [
        budget_member(budget_user(:viewer), site, :editor),
        budget_member(budget_user(:viewer), site, :viewer),
        temporary,
        nil
      ]

      for actor <- refused do
        assert {:error, %Ash.Error.Forbidden{}} = invite_as(actor, site, email)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.resend_invitation(row, %{}, actor: actor, tenant: site)
      end

      assert {:ok, resent} = Accounts.resend_invitation(row, %{}, actor: admin, tenant: site)
      assert {:ok, resent} = Accounts.resend_invitation(resent, %{}, actor: admin, tenant: site)

      assert {:error, error} = Accounts.resend_invitation(resent, %{}, actor: admin, tenant: site)
      assert InvitationRefused.in?(error, :mail_budget)
    end

    test "a platform admin the console origin withholds spends the site's share, not theirs" do
      site = org("sai-addr-withheld")
      platform = budget_member(budget_user(:admin), site, :admin)
      others = [Ecto.UUID.generate(), Ecto.UUID.generate()]
      email = budget_address([site.id | others])

      # The platform admins' share is spent, and so is the ceiling across sites.
      assert AccountThrottle.allow_mail?(:invitation, email)
      assert AccountThrottle.allow_mail?(:invitation, email)

      for other <- others,
          _ <- 1..2,
          do: assert(AccountThrottle.allow_site_invitation?(other, email) == :allow)

      # The site's first send of the window goes, whatever the ceiling.
      assert {:ok, invitation} = invite_as(platform, site, email)

      # The second is over the ceiling, and told only that it couldn't be sent.
      assert {:error, error} =
               Accounts.resend_invitation(invitation, %{}, actor: platform, tenant: site)

      assert InvitationRefused.in?(error, :undeliverable)
      refute InvitationRefused.in?(error, :mail_budget)
    end
  end
end
