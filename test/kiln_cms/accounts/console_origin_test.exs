defmodule KilnCMS.Accounts.ConsoleOriginTest do
  @moduledoc """
  Platform-admin power while the console shares an origin with several
  organizations' sites (threat model, residual 16; ADR 0093): no write but
  the power-reducing ones, no read of personal data, through
  `KilnCMS.Accounts.Checks.PlatformAdmin` and the `:platform` branch of
  `KilnCMS.Accounts.Checks.AdminOfMembershipOrg`.

  "Shared origin" here is the suite's own configuration (no
  `KILN_CONSOLE_HOST`) plus a second organization seeded in the test's
  sandbox. "Console host" is `KilnCMS.ConsoleOriginHelpers.declare_console_host/0`,
  which sets the refusal's console-host input for this test process alone, so
  the module stays async. The verdict-tracking cases, which write VM-global
  state, are `KilnCMS.Accounts.ConsoleOriginTrackingTest`.
  """
  use KilnCMS.DataCase, async: true

  require Ash.Query

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.Test.BackupDestinations, only: [destination!: 2]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Checks.AdminOfMembershipOrg
  alias KilnCMS.Accounts.Checks.PlatformAdmin
  alias KilnCMS.Accounts.ConsoleOrigin
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.SignOutEveryone
  alias KilnCMS.Accounts.User
  alias KilnCMS.Backups
  alias KilnCMS.Billing
  alias KilnCMS.ConsoleOriginHelpers
  alias KilnCMS.Mail
  alias KilnCMS.Test.BackupSchedules

  @moduletag :capture_log

  defp uniq, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "co-#{role}-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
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

  # The check's context, as the authorizer hands it over: the resource and the
  # action under authorization.
  defp context(resource, action_name),
    do: %{resource: resource, action: Ash.Resource.Info.action(resource, action_name)}

  defp shared_origin!, do: org("co-second")

  defp forbidden?({:error, %Ash.Error.Forbidden{}}), do: true
  defp forbidden?(_other), do: false

  describe "the lists" do
    test "the power-reducing writes are exactly these" do
      assert ConsoleOrigin.power_reducing() == [
               {Backups.Run, :cancel},
               {Backups.Run, :cancel_resume},
               {Backups.Run, :cancel_resend},
               {Accounts.ApiKey, :revoke},
               {Accounts.User, :revoke_temporary_role},
               {Accounts.User, :expire_role_grant},
               {Accounts.OrgMembership, :revoke_temporary_role},
               {Accounts.OrgMembership, :expire_role_grant},
               {Accounts.InstanceSessions, :sign_out_everyone},
               {Accounts.OrgMembership, :destroy},
               {Accounts.Invitation, :revoke},
               {Backups.DestinationConfig, :destroy},
               {Backups.DestinationConfig, :reorder},
               {KilnCMS.Security.UpgradeRequest, :cancel},
               {KilnCMS.Security.UpdaterCredential, :revoke}
             ]
    end

    test "every pair names an action that exists, and none of them confers anything" do
      for {resource, name} <- ConsoleOrigin.power_reducing() do
        action = Ash.Resource.Info.action(resource, name)
        assert action, "#{inspect(resource)} has no #{name} action"
        assert action.type in [:update, :destroy, :action]

        if action.type == :update,
          do: assert(Enum.all?(action.accept, &(&1 == :position)), inspect({resource, name}))
      end
    end

    test "the personal-data resources are exactly these" do
      assert ConsoleOrigin.personal_data() == [
               Accounts.User,
               Accounts.OrgMembership,
               Accounts.Invitation,
               Accounts.ApiKey,
               Accounts.PushSubscription,
               Accounts.Passkey,
               KilnCMS.Mail.SuppressedRecipient,
               KilnCMS.Billing.WebhookEvent,
               KilnCMS.Security.InstanceEvent
             ]
    end

    test "the operational generic reads are exactly these, and are generic actions" do
      assert ConsoleOrigin.operational_reads() == [
               {KilnCMS.Security.PluginHealthReport, :cached},
               {Backups.Run, :check_download}
             ]

      for {resource, name} <- ConsoleOrigin.operational_reads(),
          do: assert(%{type: :action} = Ash.Resource.Info.action(resource, name))
    end

    # Closed (#3863): an entry is a trigger that gives a script nothing. One
    # that sends what its caller says, or changes stored data, never is.
    test "the power-neutral actions are exactly these, and are generic actions" do
      assert ConsoleOrigin.power_neutral() == [{KilnCMS.Security.PluginHealthReport, :check}]

      for {resource, name} <- ConsoleOrigin.power_neutral() do
        assert %{type: :action} = Ash.Resource.Info.action(resource, name)
        refute {resource, name} in ConsoleOrigin.operational_reads()
        refute {resource, name} in ConsoleOrigin.power_reducing()
      end
    end
  end

  describe "PlatformAdmin under a shared origin" do
    setup do
      shared_origin!()
      %{admin: user(:admin)}
    end

    test "refuses a write", %{admin: admin} do
      refute PlatformAdmin.match?(admin, context(Accounts.User, :manage_access), [])
      refute PlatformAdmin.match?(admin, context(Accounts.Organization, :update), [])
      refute PlatformAdmin.match?(admin, context(Backups.Schedule, :destroy), [])
    end

    test "refuses a generic action unless it is an operational read or power-neutral",
         %{admin: admin} do
      refute PlatformAdmin.match?(admin, context(Accounts.Invitation, :add_or_invite), [])
      refute PlatformAdmin.match?(admin, context(Backups.Run, :download), [])
      assert PlatformAdmin.match?(admin, context(Backups.Run, :check_download), [])

      assert PlatformAdmin.match?(
               admin,
               context(KilnCMS.Security.PluginHealthReport, :cached),
               []
             )

      assert PlatformAdmin.match?(
               admin,
               context(KilnCMS.Security.PluginHealthReport, :check),
               []
             )
    end

    test "allows every power-reducing write", %{admin: admin} do
      for {resource, name} <- ConsoleOrigin.power_reducing(),
          do: assert(PlatformAdmin.match?(admin, context(resource, name), []), inspect(name))
    end

    test "refuses a read of every personal-data resource", %{admin: admin} do
      for resource <- ConsoleOrigin.personal_data() do
        read = Ash.Resource.Info.primary_action!(resource, :read)

        refute PlatformAdmin.match?(admin, %{resource: resource, action: read}, []),
               inspect(resource)
      end
    end

    test "allows an operational read", %{admin: admin} do
      assert PlatformAdmin.match?(admin, context(Backups.Run, :history), [])
      assert PlatformAdmin.match?(admin, context(Backups.Schedule, :read), [])
      assert PlatformAdmin.match?(admin, context(Mail.Settings, :read), [])
      assert PlatformAdmin.match?(admin, context(Accounts.Organization, :read), [])
    end

    test "counts a context with no action, or a generic one, as a write", %{admin: admin} do
      refute PlatformAdmin.match?(admin, %{}, [])
      refute PlatformAdmin.match?(admin, %{resource: Accounts.User, action: nil}, [])

      refute PlatformAdmin.match?(
               admin,
               %{resource: Accounts.User, action: %{type: :action, name: :anything}},
               []
             )
    end

    test "refuses an admin only through a temporary grant" do
      granted =
        user(:editor, %{
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        })

      assert PlatformAdmin.match?(granted, context(Backups.Run, :history), [])
      refute PlatformAdmin.match?(granted, context(Accounts.User, :manage_access), [])
    end

    test "never matches a system actor or nobody" do
      refute PlatformAdmin.match?(Backups.system(), context(Backups.Run, :history), [])
      refute PlatformAdmin.match?(nil, context(Backups.Run, :history), [])
    end
  end

  describe "PlatformAdmin, allowed" do
    test "with one organization" do
      admin = user(:admin)
      assert PlatformAdmin.match?(admin, context(Accounts.User, :manage_access), [])
      assert PlatformAdmin.match?(admin, context(Accounts.User, :read), [])
    end

    test "with a console host" do
      shared_origin!()
      admin = user(:admin)
      ConsoleOriginHelpers.declare_console_host()

      assert PlatformAdmin.match?(admin, context(Accounts.User, :manage_access), [])
      assert PlatformAdmin.match?(admin, context(Accounts.User, :read), [])
      assert PlatformAdmin.match?(admin, %{}, [])
    end
  end

  describe "the refusal's cost" do
    test "with a console host it reads nothing" do
      ConsoleOriginHelpers.declare_console_host()

      {nil, queries} =
        KilnCMS.Test.QueryCounting.queries(fn -> KilnCMSWeb.Tenant.console_origin_refusal() end)

      assert queries == []
    end

    test "an action it doesn't cover reads nothing" do
      shared_origin!()

      {false, queries} =
        KilnCMS.Test.QueryCounting.queries(fn ->
          ConsoleOrigin.refuses?(context(Backups.Run, :history))
        end)

      assert queries == []
    end

    test "a count it can't read refuses" do
      assert KilnCMSWeb.Tenant.console_origin_refusal(nil, :unknown, :single) ==
               :console_shares_origin
    end
  end

  # Each through the code interface, as a script driving the console would
  # reach it: refused under a shared origin, allowed with a console host.
  describe "the writes that take over an instance" do
    setup do
      admin = user(:admin)
      target = user(:editor)

      # Made while one organization exists. The mail and billing singletons are
      # made in their own tests: two singleton inserts in one async test
      # transaction can deadlock against another module's, in the other order.
      schedule = BackupSchedules.schedule!(%{}, admin)

      shared_origin!()
      %{admin: admin, target: target, schedule: schedule}
    end

    test "granting the platform admin role", %{admin: admin, target: target} do
      grant = %{
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      }

      assert forbidden?(Accounts.grant_user_temporary_role(target, grant, actor: admin))
      assert forbidden?(Accounts.manage_user_access(target, %{role: :admin}, actor: admin))
      assert Ash.reload!(target, authorize?: false).role == :editor

      ConsoleOriginHelpers.declare_console_host()

      assert {:ok, %{granted_role: :admin}} =
               Accounts.grant_user_temporary_role(target, grant, actor: admin)
    end

    test "minting an API key", %{admin: admin, target: target} do
      expires = DateTime.add(DateTime.utc_now(), 30, :day)

      assert forbidden?(Accounts.mint_api_key(target.id, "co", expires, %{}, actor: admin))
      assert Accounts.list_api_keys!(target.id, authorize?: false) == []

      ConsoleOriginHelpers.declare_console_host()
      assert {:ok, _key} = Accounts.mint_api_key(target.id, "co", expires, %{}, actor: admin)
    end

    test "repointing mail", %{admin: admin} do
      mail = Mail.ensure_settings!()

      assert forbidden?(Mail.set_mail_server_ip(mail, %{server_ip: "203.0.113.7"}, actor: admin))

      ConsoleOriginHelpers.declare_console_host()

      assert {:ok, %{server_ip: "203.0.113.7"}} =
               Mail.set_mail_server_ip(mail, %{server_ip: "203.0.113.7"}, actor: admin)
    end

    test "storing a billing secret", %{admin: admin} do
      billing = Billing.ensure_settings!()

      assert forbidden?(
               Billing.store_billing_secret(billing, :secret_key, "sk_test_co", actor: admin)
             )
    end

    test "changing an organization", %{admin: admin} do
      site = org("co-target")
      assert forbidden?(Accounts.update_organization(site, %{name: "Taken"}, actor: admin))

      ConsoleOriginHelpers.declare_console_host()

      assert {:ok, %{name: "Taken"}} =
               Accounts.update_organization(site, %{name: "Taken"}, actor: admin)
    end

    test "changing or deleting a backup schedule", %{admin: admin, schedule: schedule} do
      assert forbidden?(Backups.update_backup_schedule(schedule, %{enabled: false}, actor: admin))
      assert forbidden?(Backups.destroy_backup_schedule(schedule, actor: admin))
      assert Backups.get_backup_schedule!(schedule.id, actor: admin).enabled

      ConsoleOriginHelpers.declare_console_host()
      assert :ok = Backups.destroy_backup_schedule(schedule, actor: admin)
    end

    test "adding or inviting a member (a generic action)", %{admin: admin} do
      site = org("co-invite")

      assert forbidden?(
               Accounts.add_or_invite_member(
                 %{organization_id: site.id, email: "invitee-#{uniq()}@example.com"},
                 actor: admin
               )
             )
    end

    test "a bulk write goes through the same check", %{admin: admin, schedule: schedule} do
      result =
        Backups.Schedule
        |> Ash.Query.filter(id == ^schedule.id)
        |> Ash.bulk_destroy(:destroy, %{},
          actor: admin,
          domain: Backups,
          return_errors?: true,
          strategy: [:atomic, :stream]
        )

      assert result.status == :error
      assert Backups.get_backup_schedule!(schedule.id, actor: admin)
    end

    test "the can? helpers the console renders from say no, then yes", %{
      admin: admin,
      target: target
    } do
      refute Accounts.can_manage_user_access?(admin, target, %{role: :admin})
      refute Backups.can_create_backup_schedule?(admin, %{components: [:db]})

      ConsoleOriginHelpers.declare_console_host()
      assert Accounts.can_manage_user_access?(admin, target, %{role: :admin})
    end
  end

  describe "the power-reducing writes, under a shared origin" do
    setup do
      admin = user(:admin)
      shared_origin!()
      %{admin: admin}
    end

    test "revoking an API key", %{admin: admin} do
      owner = user(:viewer)
      expires = DateTime.add(DateTime.utc_now(), 30, :day)
      key = Accounts.mint_api_key!(owner.id, "co", expires, %{}, authorize?: false)

      assert {:ok, _revoked} = Accounts.revoke_api_key(key, actor: admin)
    end

    test "ending a temporary role, on the account and on a membership", %{admin: admin} do
      expires = DateTime.add(DateTime.utc_now(), 3600)
      granted = user(:editor, %{granted_role: :admin, granted_role_expires_at: expires})

      assert {:ok, %{granted_role: nil}} =
               Accounts.revoke_user_temporary_role(granted, actor: admin)

      member =
        member!(user(:viewer), Accounts.default_org_id(), :viewer, %{
          granted_role: :admin,
          granted_role_expires_at: expires
        })

      assert {:ok, %{granted_role: nil}} =
               Accounts.revoke_membership_temporary_role(member, actor: admin)
    end

    test "the revoke can only clear", %{admin: admin} do
      target = user(:editor)

      assert {:ok, %{granted_role: nil}} =
               Accounts.revoke_user_temporary_role(target, actor: admin)

      assert %{role: :editor, granted_role: nil} = Ash.reload!(target, authorize?: false)
    end

    test "removing a member and revoking an invitation", %{admin: admin} do
      site = org("co-remove")
      person = user(:viewer)
      member!(person, Accounts.default_org_id(), :viewer)
      member = member!(person, site.id, :viewer)
      assert :ok = Accounts.remove_org_membership(member, actor: admin)

      invitation =
        Accounts.invite_to_org!(%{organization_id: site.id, email: "inv-#{uniq()}@example.com"},
          authorize?: false
        )

      assert :ok = Accounts.revoke_invitation(invitation, actor: admin)
    end

    test "removing an account's last membership is refused: it would hand back the global role",
         %{admin: admin} do
      person = user(:editor)
      last = member!(person, Accounts.default_org_id(), :viewer)

      assert {:error, %Ash.Error.Invalid{}} = Accounts.remove_org_membership(last, actor: admin)
      assert [_] = Accounts.list_memberships_for_user!(person.id, authorize?: false)

      ConsoleOriginHelpers.declare_console_host()
      assert :ok = Accounts.remove_org_membership(last, actor: admin)
    end

    test "removing a reader's last membership is allowed: there is nothing to fall back to",
         %{admin: admin} do
      reader = user(:viewer)
      last = member!(reader, org("co-reader").id, :viewer)
      assert :ok = Accounts.remove_org_membership(last, actor: admin)

      for attrs <- [
            %{audiences: [:member]},
            %{
              granted_role: :editor,
              granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
            }
          ] do
        person = Ash.Seed.update!(user(:viewer), attrs)
        last = member!(person, org("co-reader").id, :viewer)
        assert {:error, %Ash.Error.Invalid{}} = Accounts.remove_org_membership(last, actor: admin)
      end
    end

    test "removing a pending or rejected membership is refused", %{admin: admin} do
      person = user(:editor)
      member!(person, org("co-keep").id, :viewer)

      for status <- [:pending, :rejected] do
        row = member!(person, org("co-#{status}").id, :viewer, %{status: status})
        assert {:error, %Ash.Error.Invalid{}} = Accounts.remove_org_membership(row, actor: admin)
      end
    end

    test "signing everyone out (a generic action)", %{admin: admin} do
      assert {:ok, _count} =
               Accounts.sign_out_everyone_on_every_site(
                 %{confirmation: SignOutEveryone.phrase()},
                 actor: admin
               )
    end

    test "deleting and reordering a backup destination" do
      admin = user(:admin)
      ConsoleOriginHelpers.declare_console_host()
      row = destination!(%{}, admin)
      ConsoleOriginHelpers.forget_console_host()

      assert {:ok, _moved} = Backups.reorder_backup_destination(row, %{position: 5}, actor: admin)
      assert :ok = Backups.destroy_backup_destination(row, actor: admin)
    end
  end

  describe "personal data under a shared origin" do
    setup do
      admin = user(:admin)
      other = user(:viewer)
      site = org("co-reads")
      member!(other, site.id, :viewer)

      Accounts.invite_to_org!(%{organization_id: site.id, email: "inv-#{uniq()}@example.com"},
        authorize?: false
      )

      expires = DateTime.add(DateTime.utc_now(), 30, :day)
      Accounts.mint_api_key!(other.id, "co", expires, %{}, authorize?: false)
      %{admin: admin, other: other, site: site}
    end

    test "the account list falls through to the admin's own record", %{admin: admin} do
      assert [%{id: id}] = Accounts.list_users!(actor: admin)
      assert id == admin.id
    end

    test "another account's memberships, invitations and keys read as none", ctx do
      assert Accounts.list_memberships_for_org!(ctx.site.id, actor: ctx.admin) == []
      assert Accounts.list_invitations_for_org!(ctx.site.id, actor: ctx.admin) == []
      assert Accounts.list_api_keys!(ctx.other.id, actor: ctx.admin) == []
      assert Accounts.list_passkeys!(ctx.other.id, actor: ctx.admin) == []
      assert Accounts.list_push_subscriptions!(ctx.other.id, actor: ctx.admin) == []
      assert Mail.list_suppressed_recipients!(actor: ctx.admin) == []
    end

    test "the request's own org's memberships and invitations read, and no other's", ctx do
      assert [_member] =
               Accounts.list_memberships_for_org!(ctx.site.id, actor: ctx.admin, tenant: ctx.site)

      assert [_invitation] =
               Accounts.list_invitations_for_org!(ctx.site.id, actor: ctx.admin, tenant: ctx.site)

      other = org("co-elsewhere")

      assert Accounts.list_memberships_for_org!(ctx.site.id, actor: ctx.admin, tenant: other) ==
               []

      assert Accounts.list_invitations_for_org!(ctx.site.id, actor: ctx.admin, tenant: other) ==
               []

      # An editor gets nothing from it.
      editor = user(:editor)

      assert Accounts.list_memberships_for_org!(ctx.site.id, actor: editor, tenant: ctx.site) ==
               []
    end

    test "with a console host they read again", ctx do
      ConsoleOriginHelpers.declare_console_host()
      assert length(Accounts.list_users!(actor: ctx.admin)) > 1
      assert [_member] = Accounts.list_memberships_for_org!(ctx.site.id, actor: ctx.admin)
      assert [_key] = Accounts.list_api_keys!(ctx.other.id, actor: ctx.admin)
    end
  end

  describe "self-service under a shared origin" do
    setup do
      shared_origin!()
      %{admin: user(:admin)}
    end

    test "a platform admin still updates their own profile", %{admin: admin} do
      assert {:ok, %{name: "Op"}} = Accounts.update_profile(admin, %{name: "Op"}, actor: admin)
    end

    test "and may destroy their own passkey, not another's", %{admin: admin} do
      own = Ash.Seed.seed!(Accounts.Passkey, passkey_attrs(admin))
      theirs = Ash.Seed.seed!(Accounts.Passkey, passkey_attrs(user(:viewer)))

      assert Ash.can?({own, :destroy}, admin)
      refute Ash.can?({theirs, :destroy}, admin)
    end
  end

  defp passkey_attrs(user) do
    %{
      user_id: user.id,
      credential_id: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
      public_key: :crypto.strong_rand_bytes(32),
      sign_count: 0,
      name: "co-#{uniq()}"
    }
  end

  # Registrations are decided by `AdminOfMembershipOrg`, on the org the row
  # names, not the request's host: the platform branch of the tier there would
  # let a script on one site decide another's queue.
  describe "deciding another site's registration under a shared origin" do
    setup do
      site_a = org("co-a")
      site_b = org("co-b")
      applicant = user(:viewer)
      row = member!(applicant, site_a.id, :viewer, %{status: :pending})
      %{site_a: site_a, site_b: site_b, row: row}
    end

    test "a platform admin acting from site B is refused site A's", ctx do
      admin = user(:admin)

      assert forbidden?(
               Accounts.approve_registration(ctx.row, %{}, actor: admin, tenant: ctx.site_b.id)
             )

      refute AdminOfMembershipOrg.match?(
               admin,
               %{
                 subject: Ash.Changeset.for_update(ctx.row, :approve_registration, %{}),
                 resource: OrgMembership,
                 action: Ash.Resource.Info.action(OrgMembership, :approve_registration)
               },
               []
             )
    end

    test "a platform admin reads no site's queue", ctx do
      admin = user(:admin)
      assert Accounts.list_registration_queue!(ctx.site_a.id, :pending, actor: admin) == []

      ConsoleOriginHelpers.declare_console_host()

      assert [%{id: id}] =
               Accounts.list_registration_queue!(ctx.site_a.id, :pending, actor: admin)

      assert id == ctx.row.id
    end

    test "an admin member of site A still decides it", ctx do
      admin = user(:admin)
      member!(admin, ctx.site_a.id, :admin)

      assert {:ok, %{status: :active}} =
               Accounts.approve_registration(ctx.row, %{}, actor: admin, tenant: ctx.site_b.id)
    end

    # #2515: the membership must be a standing admin one; a grant to admin on
    # it does not stand in for the platform power withheld here.
    test "a platform admin whose site A admin tier is a temporary grant is refused", ctx do
      admin = user(:admin)

      member!(admin, ctx.site_a.id, :viewer, %{
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

      assert forbidden?(
               Accounts.approve_registration(ctx.row, %{}, actor: admin, tenant: ctx.site_b.id)
             )
    end

    test "with a console host the platform admin decides it", ctx do
      ConsoleOriginHelpers.declare_console_host()

      assert {:ok, %{status: :active}} =
               Accounts.approve_registration(ctx.row, %{}, actor: user(:admin))
    end
  end
end
