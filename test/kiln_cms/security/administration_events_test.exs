defmodule KilnCMS.Security.AdministrationEventsTest do
  @moduledoc """
  The administration half of the security audit log (#2241): role grants and
  revocations, time-boxed elevation, API keys, single sign-on configuration and
  site settings. Each emits from the action that does the work, in its
  transaction, with the actor, the org, the client address and an allowlisted
  metadata map that never carries a secret.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Security
  alias KilnCMS.Security.AuthEvents

  @moduletag :capture_log

  defp uniq, do: System.unique_integer([:positive])
  defp default_org, do: KilnCMS.Accounts.default_org_id()

  defp user(role) do
    Ash.Seed.seed!(Accounts.User, %{
      email: "adm-#{role}-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  # The context an admin LiveView passes: client address, user agent and org.
  defp ctx(org_id \\ nil) do
    conn =
      Plug.Test.conn(:get, "/")
      |> Map.put(:remote_ip, {203, 0, 113, 7})
      |> Plug.Conn.put_req_header("user-agent", "AuditTest/1.0")

    AuthEvents.context(conn, org_id || default_org())
  end

  # Every event of an org, oldest first, read as an admin of that org.
  defp events(org_id \\ nil, type \\ nil) do
    org_id = org_id || default_org()

    events =
      Security.list_events!(actor: user(:admin), tenant: org_id, page: [limit: 200])
      |> page_results()

    events = Enum.reverse(events)
    if type, do: Enum.filter(events, &(&1.type == type)), else: events
  end

  defp page_results(%{results: results}), do: results
  defp page_results(list) when is_list(list), do: list

  defp member!(user, org_id, role) do
    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: org_id,
      user_id: user.id,
      role: role
    })
  end

  defp assert_request(event) do
    assert event.ip == "203.0.113.7"
    assert event.user_agent == "AuditTest/1.0"
  end

  describe "role_granted / role_revoked on a user's standing role" do
    test "a raised role records who, whom, from what to what, and where from" do
      admin = user(:admin)
      subject = user(:editor)

      assert {:ok, _} =
               Accounts.manage_user_access(subject, %{role: :admin}, actor: admin, context: ctx())

      assert [event] = events(nil, :role_granted)
      assert event.actor_id == admin.id
      assert event.actor_label == to_string(admin.email)
      assert event.target_type == "user"
      assert event.target_id == subject.id
      assert event.org_id == default_org()

      assert event.metadata == %{
               "role" => "admin",
               "previous_role" => "editor",
               "level" => "platform"
             }

      assert_request(event)
    end

    test "a lowered role records role_revoked naming the role taken away" do
      admin = user(:admin)
      subject = user(:admin)

      assert {:ok, _} =
               Accounts.manage_user_access(subject, %{role: :viewer},
                 actor: admin,
                 context: ctx()
               )

      assert [event] = events(nil, :role_revoked)
      assert event.target_id == subject.id
      assert event.metadata == %{"role" => "admin", "level" => "platform", "change" => "demoted"}
      assert_request(event)
    end

    test "an edit that leaves the role alone records nothing" do
      admin = user(:admin)
      subject = user(:editor)

      assert {:ok, _} =
               Accounts.manage_user_access(subject, %{role: :editor, editable_types: ["post"]},
                 actor: admin,
                 context: ctx()
               )

      assert events() == []
    end

    test "without a request context the event still records, without an address" do
      admin = user(:admin)
      subject = user(:editor)

      assert {:ok, _} =
               Accounts.manage_user_access(subject, %{role: :admin},
                 actor: admin,
                 context: %{security_tenant: default_org()}
               )

      assert [event] = events(nil, :role_granted)
      assert event.actor_id == admin.id
      assert is_nil(event.ip)
      assert is_nil(event.user_agent)
    end

    test "an editor or viewer who is refused records nothing" do
      subject = user(:viewer)

      for role <- [:editor, :viewer] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.manage_user_access(subject, %{role: :admin},
                   actor: user(role),
                   context: ctx()
                 )
      end

      assert events() == []
    end

    test "rolls back with the action" do
      admin = user(:admin)
      subject = user(:editor)

      KilnCMS.Repo.transaction(fn ->
        {:ok, _} =
          Accounts.manage_user_access(subject, %{role: :admin}, actor: admin, context: ctx())

        assert [_] = events(nil, :role_granted)
        KilnCMS.Repo.rollback(:undo)
      end)

      assert events() == []
      assert Accounts.get_user!(subject.id, authorize?: false).role == :editor
    end
  end

  describe "role_granted / role_revoked on a membership" do
    @tag :console_host_declared
    test "a created membership is a grant, in the membership's own org" do
      other = org("adm-other")
      admin = user(:admin)
      subject = user(:viewer)

      assert {:ok, _} =
               Accounts.create_org_membership(
                 %{organization_id: other.id, user_id: subject.id, role: :editor},
                 actor: admin,
                 context: ctx(default_org())
               )

      assert [event] = events(other.id, :role_granted)
      assert event.target_id == subject.id
      assert event.metadata == %{"role" => "editor", "level" => "site"}
      assert event.org_id == other.id
      assert_request(event)

      # The acting admin's own org never sees another org's grant.
      assert events(default_org()) == []
    end

    test "raising and lowering the role, and an audience-only edit" do
      admin = user(:admin)
      subject = user(:viewer)
      membership = member!(subject, default_org(), :viewer)

      assert {:ok, membership} =
               Accounts.update_org_membership(membership, %{role: :editor},
                 actor: admin,
                 context: ctx()
               )

      assert [granted] = events(nil, :role_granted)

      assert granted.metadata == %{
               "role" => "editor",
               "previous_role" => "viewer",
               "level" => "site"
             }

      assert {:ok, membership} =
               Accounts.update_org_membership(membership, %{audiences: []},
                 actor: admin,
                 context: ctx()
               )

      assert length(events()) == 1

      assert {:ok, _} =
               Accounts.update_org_membership(membership, %{role: :viewer},
                 actor: admin,
                 context: ctx()
               )

      assert [revoked] = events(nil, :role_revoked)
      assert revoked.metadata == %{"role" => "editor", "level" => "site", "change" => "demoted"}
      assert revoked.target_id == subject.id
    end

    test "removing a membership revokes its role" do
      admin = user(:admin)
      subject = user(:editor)
      membership = member!(subject, default_org(), :editor)

      assert :ok = Accounts.remove_org_membership(membership, actor: admin, context: ctx())

      # The account's last row, so its standing editor role is lowered with it
      # (`Changes.RevokeLegacyTier`): one site event, one platform event.
      assert [event, demoted] =
               nil |> events(:role_revoked) |> Enum.sort_by(&(&1.metadata["level"] != "site"))

      assert event.metadata == %{"role" => "editor", "level" => "site", "change" => "removed"}
      assert event.target_id == subject.id
      assert_request(event)

      assert demoted.metadata == %{
               "role" => "editor",
               "level" => "platform",
               "change" => "demoted"
             }

      assert demoted.target_id == subject.id
      assert_request(demoted)
    end

    # The billing recompute's `create_viewer` and the legacy carry insert
    # this way: an upsert that updates nothing on conflict.
    defp upsert_viewer(subject) do
      Accounts.create_org_membership(
        %{organization_id: default_org(), user_id: subject.id, role: :viewer},
        authorize?: false,
        upsert?: true,
        upsert_identity: :unique_membership,
        upsert_fields: [],
        context: ctx()
      )
    end

    test "an upsert create that meets the row already there grants nothing" do
      subject = user(:viewer)
      existing = member!(subject, default_org(), :admin)

      assert {:ok, membership} = upsert_viewer(subject)
      assert membership.id == existing.id
      assert membership.role == :admin

      assert events(nil, :role_granted) == []
    end

    test "an upsert create that inserts a row is still a grant" do
      subject = user(:viewer)

      assert {:ok, _membership} = upsert_viewer(subject)

      assert [event] = events(nil, :role_granted)
      assert event.target_id == subject.id
      assert event.metadata == %{"role" => "viewer", "level" => "site"}
    end

    test "carrying a legacy account twice grants once" do
      subject = user(:editor)

      assert {:ok, _} =
               Accounts.LegacyAffiliation.ensure_default_membership(subject, authorize?: false)

      assert {:ok, _} =
               Accounts.LegacyAffiliation.ensure_default_membership(subject, authorize?: false)

      assert [event] = events(nil, :role_granted)
      assert event.metadata == %{"role" => "editor", "level" => "site", "via" => "legacy_carry"}
    end

    test "an editor refused the write records nothing" do
      subject = user(:viewer)

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.create_org_membership(
                 %{organization_id: default_org(), user_id: subject.id, role: :admin},
                 actor: user(:editor),
                 context: ctx()
               )

      assert events() == []
    end

    test "erasing the member writes no event" do
      admin = user(:admin)
      subject = user(:editor)
      member!(subject, default_org(), :editor)

      assert {:ok, _} = Accounts.anonymize_user(subject, actor: admin, context: ctx())

      assert events() == []
    end
  end

  describe "member_invited / invitation_revoked (#2135)" do
    @tag :console_host_declared
    test "an invitation, a resend and a revoke, in the invited site's log, never the address" do
      other = org("adm-invite")
      admin = user(:admin)
      email = "adm-invitee-#{uniq()}@example.com"

      invitation =
        Accounts.invite_to_org!(
          %{organization_id: other.id, email: email, role: :editor},
          actor: admin,
          context: ctx(default_org())
        )

      assert [invited] = events(other.id, :member_invited)
      assert invited.target_type == "invitation"
      assert invited.target_id == invitation.id
      assert invited.metadata == %{"role" => "editor", "resent" => false}
      assert_request(invited)

      Accounts.resend_invitation!(invitation, %{}, actor: admin, context: ctx(default_org()))
      assert [_, resent] = events(other.id, :member_invited)
      assert resent.metadata == %{"role" => "editor", "resent" => true}

      :ok = Accounts.revoke_invitation(invitation, actor: admin, context: ctx(default_org()))
      assert [revoked] = events(other.id, :invitation_revoked)
      assert revoked.metadata == %{"role" => "editor"}

      refute other.id |> events() |> inspect() |> String.contains?(email)
      assert events(default_org()) == []
    end

    test "an editor refused the invitation records nothing" do
      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.invite_to_org(
                 %{organization_id: default_org(), email: "adm-refused-#{uniq()}@example.com"},
                 actor: user(:editor),
                 context: ctx()
               )

      assert events() == []
    end

    @tag :console_host_declared
    test "accepting records the role grant, with no person behind it" do
      admin = user(:admin)
      other = org("adm-accept")

      invitation =
        Accounts.invite_to_org!(
          %{organization_id: other.id, email: "adm-accept-#{uniq()}@example.com", role: :viewer},
          actor: admin
        )

      {:ok, user} =
        Accounts.register_with_invitation(
          %{
            token: invitation.__metadata__.token,
            password: "password123456",
            password_confirmation: "password123456"
          },
          authorize?: false,
          context: ctx(other.id)
        )

      assert [granted] = events(other.id, :role_granted)
      assert granted.target_id == user.id
      assert granted.actor_id == nil
      assert granted.metadata == %{"role" => "viewer", "level" => "site"}
    end
  end

  describe "elevation_granted" do
    test "a time-boxed grant on the account records the role and the minutes" do
      admin = user(:admin)
      subject = user(:editor)
      expires = DateTime.add(DateTime.utc_now(), 2, :hour)

      assert {:ok, _} =
               Accounts.grant_user_temporary_role(
                 subject,
                 %{granted_role: :admin, granted_role_expires_at: expires},
                 actor: admin,
                 context: ctx()
               )

      assert [event] = events(nil, :elevation_granted)
      assert event.actor_id == admin.id
      assert event.target_id == subject.id
      assert event.metadata["role"] == "admin"
      assert event.metadata["minutes"] in 119..120
      assert_request(event)
    end

    test "ending it early is a revocation of the elevated role" do
      admin = user(:admin)
      subject = user(:editor)
      expires = DateTime.add(DateTime.utc_now(), 2, :hour)

      {:ok, subject} =
        Accounts.grant_user_temporary_role(
          subject,
          %{granted_role: :admin, granted_role_expires_at: expires},
          actor: admin,
          context: ctx()
        )

      assert {:ok, _} =
               Accounts.grant_user_temporary_role(
                 subject,
                 %{granted_role: nil, granted_role_expires_at: nil},
                 actor: admin,
                 context: ctx()
               )

      assert [event] = events(nil, :role_revoked)

      assert event.metadata == %{
               "role" => "admin",
               "level" => "platform",
               "change" => "grant_revoked"
             }
    end

    @tag :console_host_declared
    test "the membership twin records in its own org" do
      other = org("adm-elev")
      admin = user(:admin)
      subject = user(:editor)
      membership = member!(subject, other.id, :editor)
      expires = DateTime.add(DateTime.utc_now(), 90, :minute)

      assert {:ok, _} =
               Accounts.grant_membership_temporary_role(
                 membership,
                 %{granted_role: :admin, granted_role_expires_at: expires},
                 actor: admin,
                 context: ctx()
               )

      assert [event] = events(other.id, :elevation_granted)
      assert event.metadata["role"] == "admin"
      assert event.target_id == subject.id
      assert events(default_org()) == []
    end

    test "a refused editor records nothing" do
      subject = user(:viewer)

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.grant_user_temporary_role(
                 subject,
                 %{
                   granted_role: :admin,
                   granted_role_expires_at: DateTime.add(DateTime.utc_now(), 1, :hour)
                 },
                 actor: user(:editor),
                 context: ctx()
               )

      assert events() == []
    end

    test "the expiry sweep records nothing" do
      subject = user(:editor)
      expires = DateTime.add(DateTime.utc_now(), 1, :hour)

      {:ok, subject} =
        Accounts.grant_user_temporary_role(
          subject,
          %{granted_role: :admin, granted_role_expires_at: expires},
          actor: user(:admin),
          context: ctx()
        )

      before = length(events())

      assert {:ok, _} =
               Accounts.expire_user_role_grant(subject, authorize?: false, context: ctx())

      assert length(events()) == before
    end
  end

  describe "api_key_created / api_key_revoked" do
    test "minting records the name and scope, never the key or its hash" do
      admin = user(:admin)
      owner = user(:editor)
      expires = DateTime.add(DateTime.utc_now(), 30, :day)

      assert {:ok, key} =
               Accounts.mint_api_key(owner.id, "ci robot", expires, %{access: :read_write},
                 actor: admin,
                 context: ctx()
               )

      assert [event] = events(nil, :api_key_created)
      assert event.actor_id == admin.id
      assert event.target_type == "api_key"
      assert event.target_id == key.id

      assert event.metadata == %{
               "name" => "ci robot",
               "scope" => "read_write",
               "live_writes" => false,
               "cidrs" => 0
             }

      assert_request(event)

      plaintext = Ash.Resource.get_metadata(key, :plaintext_api_key)
      dump = inspect(event, limit: :infinity)
      refute dump =~ plaintext
      refute dump =~ Base.encode64(key.api_key_hash)
      refute dump =~ Base.encode16(key.api_key_hash, case: :lower)
    end

    test "revoking records once; a repeat revoke records nothing more" do
      admin = user(:admin)
      expires = DateTime.add(DateTime.utc_now(), 30, :day)

      {:ok, key} =
        Accounts.mint_api_key(user(:viewer).id, "old", expires, %{}, actor: admin, context: ctx())

      assert {:ok, key} = Accounts.revoke_api_key(key, actor: admin, context: ctx())
      assert [event] = events(nil, :api_key_revoked)
      assert event.target_id == key.id
      assert event.metadata == %{"name" => "old"}
      assert_request(event)

      assert {:ok, _} = Accounts.revoke_api_key(key, actor: admin, context: ctx())
      assert length(events(nil, :api_key_revoked)) == 1
    end

    test "a refused editor or viewer records nothing" do
      expires = DateTime.add(DateTime.utc_now(), 30, :day)
      owner = user(:viewer)

      for role <- [:editor, :viewer] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.mint_api_key(owner.id, "nope", expires, %{},
                   actor: user(role),
                   context: ctx()
                 )
      end

      assert events() == []
    end

    test "rotating records the new key and the retired one, from the same request" do
      admin = user(:admin)
      owner = user(:viewer)
      until = DateTime.add(DateTime.utc_now(), 90, :day)
      expires = DateTime.add(DateTime.utc_now(), 7, :day)

      {:ok, key} =
        Accounts.mint_api_key(
          owner.id,
          "svc",
          expires,
          %{access: :draft_write, rotatable_until: until},
          actor: admin,
          context: ctx()
        )

      {:ok, actor} =
        Accounts.actor_from_api_key(Ash.Resource.get_metadata(key, :plaintext_api_key))

      assert {:ok, new} = Accounts.rotate_api_key(actor: actor, context: ctx())

      assert [_minted, rotated] = events(nil, :api_key_created)
      assert rotated.target_id == new.id

      assert rotated.metadata == %{
               "name" => "svc",
               "scope" => "draft_write",
               "via" => "rotate",
               "cidrs" => 0
             }

      assert rotated.actor_id == owner.id
      assert_request(rotated)

      assert [retired] = events(nil, :api_key_revoked)
      assert retired.target_id == key.id
      assert_request(retired)
    end

    test "rolls back with the action" do
      admin = user(:admin)
      expires = DateTime.add(DateTime.utc_now(), 30, :day)

      KilnCMS.Repo.transaction(fn ->
        {:ok, _} =
          Accounts.mint_api_key(user(:viewer).id, "x", expires, %{}, actor: admin, context: ctx())

        assert [_] = events(nil, :api_key_created)
        KilnCMS.Repo.rollback(:undo)
      end)

      assert events() == []
    end
  end

  describe "sso_config_changed" do
    test "the provider: created, updated, removed, and never the issuer or secret" do
      admin = user(:admin)
      opts = [actor: admin, tenant: default_org(), context: ctx()]

      assert {:ok, row} =
               CMS.save_site_sso_provider(
                 %{
                   issuer: "https://idp.example.test",
                   client_id: "client-abc",
                   client_secret: "super-secret-value",
                   label: "Acme"
                 },
                 opts
               )

      assert {:ok, row} = CMS.update_site_sso_provider(row, %{enabled: false}, opts)
      assert :ok = CMS.reset_site_sso_provider(row, opts)

      assert [created, updated, removed] = events(nil, :sso_config_changed)

      assert Enum.map([created, updated, removed], & &1.metadata["change"]) ==
               ["created", "updated", "removed"]

      for event <- [created, updated, removed] do
        assert event.metadata["provider"] == "site_oidc"
        assert event.actor_id == admin.id
        assert_request(event)
        dump = inspect(event, limit: :infinity)
        refute dump =~ "super-secret-value"
        refute dump =~ "client-abc"
        refute dump =~ "idp.example.test"
      end

      assert events(nil, :org_setting_changed) == []
    end

    test "a verified-domain list: added, verified, removed" do
      admin = user(:admin)
      opts = [actor: admin, tenant: default_org(), context: ctx()]

      domain = "acme-#{uniq()}.sso-corp.test"
      assert {:ok, row} = CMS.add_site_sso_domain(domain, opts)
      KilnCMS.SiteSsoFixtures.publish!(row)
      assert {:ok, row} = CMS.verify_site_sso_domain(row, opts)
      assert :ok = CMS.remove_site_sso_domain(row, opts)

      assert [added, verified, removed] = events(nil, :sso_config_changed)
      assert added.metadata == %{"provider" => "site_sso_domain", "change" => "created"}
      assert verified.metadata["change"] == "updated"
      assert removed.metadata["change"] == "removed"
      refute inspect([added, verified, removed]) =~ "sso-corp"
    end

    test "an editor refused the write records nothing" do
      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.save_site_sso_provider(
                 %{issuer: "https://idp.example.test", client_id: "c", client_secret: "s3cret"},
                 actor: user(:editor),
                 tenant: default_org(),
                 context: ctx()
               )

      assert events() == []
    end

    test "another org's admin never sees them" do
      other = org("adm-sso")
      admin = user(:admin)

      assert {:ok, _} =
               CMS.save_site_sso_provider(
                 %{issuer: "https://idp.example.test", client_id: "c", client_secret: "s3cret"},
                 actor: admin,
                 tenant: default_org(),
                 context: ctx()
               )

      assert length(events(nil, :sso_config_changed)) == 1
      assert events(other.id) == []
    end
  end

  describe "org_setting_changed" do
    test "a setting save and reset record the setting's name and no values" do
      admin = user(:admin)
      opts = [actor: admin, tenant: default_org(), context: ctx()]

      assert {:ok, row} =
               CMS.save_site_code_injection(
                 %{head_html: "<script>secret-token-123</script>"},
                 opts
               )

      assert :ok = CMS.reset_site_code_injection(row, opts)

      assert [saved, reset] = events(nil, :org_setting_changed)
      assert saved.metadata == %{"setting" => "site_code_injection"}
      assert reset.metadata == %{"setting" => "site_code_injection"}
      assert saved.actor_id == admin.id
      assert saved.target_type == "site_code_injection"
      assert_request(saved)
      refute inspect(saved, limit: :infinity) =~ "secret-token-123"
    end

    test "the log's own retention window is audited" do
      admin = user(:admin)

      assert {:ok, _} =
               Security.set_retention_days(90,
                 actor: admin,
                 tenant: default_org(),
                 context: ctx()
               )

      # Its own event, saying from what to what, in place of the generic one.
      assert events(nil, :org_setting_changed) == []
      assert [event] = events(nil, :security_log_retention_changed)

      assert event.metadata == %{
               "days" => 90,
               "previous_days" => 365,
               "effective_days" => 90,
               "previous_effective_days" => 365,
               "change" => "lowered",
               "via" => "admin"
             }

      assert event.actor_id == admin.id
      assert event.target_type == "site_security_log"
      assert_request(event)
    end

    test "an IP block rule is audited on create and removal" do
      admin = user(:admin)

      opts = [
        actor: admin,
        tenant: default_org(),
        context: Map.put(ctx(), :client_ip, {198, 51, 100, 1})
      ]

      assert {:ok, rule} = CMS.create_ip_block_rule(%{cidr: "192.0.2.0/24"}, opts)
      assert :ok = CMS.destroy_ip_block_rule(rule, opts)

      assert [created, removed] = events(nil, :org_setting_changed)
      assert created.metadata == %{"setting" => "ip_block_rule"}
      assert removed.metadata == %{"setting" => "ip_block_rule"}
      refute inspect([created, removed]) =~ "192.0.2"
    end

    test "a write by the system, with no person behind it, is not an event" do
      assert {:ok, _} =
               CMS.save_site_code_injection(%{head_html: "<b>x</b>"},
                 authorize?: false,
                 tenant: default_org()
               )

      assert events() == []
    end

    test "a refused editor records nothing" do
      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.save_site_code_injection(%{head_html: "<b>x</b>"},
                 actor: user(:editor),
                 tenant: default_org(),
                 context: ctx()
               )

      assert events() == []
    end

    test "rolls back with the setting" do
      admin = user(:admin)

      KilnCMS.Repo.transaction(fn ->
        {:ok, _} =
          CMS.save_site_code_injection(%{head_html: "<b>x</b>"},
            actor: admin,
            tenant: default_org(),
            context: ctx()
          )

        assert [_] = events(nil, :org_setting_changed)
        KilnCMS.Repo.rollback(:undo)
      end)

      assert events() == []
    end

    test "each org sees only its own" do
      other = org("adm-setting")
      admin = user(:admin)

      assert {:ok, _} =
               CMS.save_site_code_injection(%{head_html: "<b>x</b>"},
                 actor: admin,
                 tenant: other.id,
                 context: ctx(other.id)
               )

      assert length(events(other.id)) == 1
      assert events(default_org()) == []
    end
  end

  describe "the metadata security alerts read (#2245)" do
    test "removing a member whose admin tier is a live grant records the admin tier taken" do
      admin = user(:admin)
      subject = user(:editor)
      membership = member!(subject, default_org(), :editor)
      expires = DateTime.add(DateTime.utc_now(), 2, :hour)

      {:ok, membership} =
        Accounts.grant_membership_temporary_role(
          membership,
          %{granted_role: :admin, granted_role_expires_at: expires},
          actor: admin,
          context: ctx()
        )

      [granted] = events(nil, :elevation_granted)
      assert granted.metadata["level"] == "site"
      refute Map.has_key?(granted.metadata, "via")

      assert :ok = Accounts.remove_org_membership(membership, actor: admin, context: ctx())

      # The platform event beside it is the account's standing role lowered
      # (`Changes.RevokeLegacyTier`): this was its last row.
      assert [event] =
               nil |> events(:role_revoked) |> Enum.filter(&(&1.metadata["level"] == "site"))

      assert event.metadata == %{"role" => "admin", "level" => "site", "change" => "removed"}
    end

    test "carrying a legacy account onto the default org is marked, grant included" do
      admin = user(:admin)
      expires = DateTime.add(DateTime.utc_now(), 2, :hour)

      legacy =
        Ash.Seed.seed!(Accounts.User, %{
          email: "legacy-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :editor,
          granted_role: :admin,
          granted_role_expires_at: expires
        })

      assert {:ok, _membership} =
               Accounts.LegacyAffiliation.ensure_default_membership(legacy,
                 actor: admin,
                 context: ctx()
               )

      assert [granted] = events(nil, :role_granted)
      assert granted.metadata == %{"role" => "editor", "level" => "site", "via" => "legacy_carry"}

      assert [elevation] = events(nil, :elevation_granted)
      assert elevation.metadata["via"] == "legacy_carry"
      assert elevation.metadata["role"] == "admin"
    end
  end

  describe "role_field_grants_changed (#3800)" do
    defp role!(admin, attrs, org_id \\ nil) do
      Accounts.create_role!(
        Map.merge(%{name: "Secret desk #{uniq()}", org_id: org_id || default_org()}, attrs),
        actor: admin,
        context: ctx()
      )
    end

    defp grant_events(role, org_id \\ nil),
      do: Enum.filter(events(org_id, :role_field_grants_changed), &(&1.target_id == role.id))

    test "making, editing and deleting a role with field grants each record counts and no names" do
      admin = user(:admin)

      role =
        role!(admin, %{
          field_grants: %{"post" => ["title", "custom_fields.summary"], "page" => []}
        })

      assert [created] = grant_events(role)
      assert created.actor_id == admin.id
      assert {created.target_type, created.target_id} == {"role", role.id}
      assert_request(created)

      assert created.metadata == %{
               "change" => "created",
               "added" => 2,
               "removed" => 0,
               "write_types" => 2,
               "read_types" => 0,
               "widened" => false
             }

      role =
        Accounts.update_role!(role, %{field_grants: %{"post" => ["slug"], "page" => []}},
          actor: admin,
          context: ctx()
        )

      assert [_created, updated] = grant_events(role)
      assert_request(updated)

      assert updated.metadata == %{
               "change" => "updated",
               "added" => 1,
               "removed" => 2,
               "write_types" => 1,
               "read_types" => 0,
               "widened" => true
             }

      assert :ok = Accounts.destroy_role(role, actor: admin, context: ctx())
      assert [_created, _updated, deleted] = grant_events(role)
      assert_request(deleted)

      assert deleted.metadata == %{
               "change" => "deleted",
               "added" => 0,
               "removed" => 1,
               "write_types" => 2,
               "read_types" => 0,
               "widened" => true
             }

      for event <- grant_events(role) do
        refute inspect(event.metadata) =~ ~r/post|page|title|summary|slug|Secret desk/
      end
    end

    test "a write that leaves both grant maps as they were records nothing" do
      admin = user(:admin)
      plain = role!(admin, %{editable_types: ["post"]})
      :ok = Accounts.destroy_role(plain, actor: admin)
      assert grant_events(plain) == []

      role = role!(admin, %{field_grants: %{"post" => ["title"]}})
      assert [_created] = grant_events(role)

      Accounts.update_role!(
        role,
        %{name: "New #{uniq()}", editable_types: ["post"], field_grants: %{"post" => ["title"]}},
        actor: admin
      )

      assert [_created] = grant_events(role)
    end

    test "the same entries in another order record nothing" do
      admin = user(:admin)
      role = role!(admin, %{field_grants: %{"post" => ["title", "slug"]}})

      Accounts.update_role!(role, %{field_grants: %{"post" => ["slug", "title"]}}, actor: admin)
      assert [_created] = grant_events(role)
    end

    test "a role holding a malformed grant from before the shape check can be deleted" do
      admin = user(:admin)

      role =
        Ash.Seed.seed!(Accounts.Role, %{
          name: "Old #{uniq()}",
          org_id: default_org(),
          field_grants: %{"post" => "title", "page" => ["title", 1]}
        })

      assert :ok = Accounts.destroy_role(role, actor: admin)
      assert [%{metadata: %{"write_types" => 1, "removed" => 1}}] = grant_events(role)
    end

    test "a delete from a stale copy counts the grants the role really held" do
      admin = user(:admin)
      stale = role!(admin, %{})
      Accounts.update_role!(stale, %{field_grants: %{"post" => ["title"]}}, actor: admin)

      assert :ok = Accounts.destroy_role(stale, actor: admin)

      assert [_updated, %{metadata: %{"change" => "deleted", "removed" => 1}}] =
               grant_events(stale)
    end

    @tag :console_host_declared
    test "a role of another site is logged there, not where the admin is" do
      admin = user(:admin)
      other = org("grants-#{uniq()}")

      role = role!(admin, %{field_grants: %{"post" => ["title"]}}, other.id)

      assert [_event] = grant_events(role, other.id)
      assert grant_events(role) == []
    end

    test "a refused editor changes nothing and records nothing" do
      role = role!(user(:admin), %{field_grants: %{"post" => ["title"]}})
      editor = user(:editor)

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.update_role(role, %{field_grants: %{}}, actor: editor)

      assert {:error, %Ash.Error.Forbidden{}} = Accounts.destroy_role(role, actor: editor)
      assert Accounts.get_role!(role.id, authorize?: false).field_grants == role.field_grants
      assert [_created] = grant_events(role)
    end

    test "widened? follows what an entry covers" do
      import KilnCMS.Security.Changes.RecordRoleFieldGrants, only: [widened?: 2]

      for {old, new, widened} <- [
            # No entry for a type is no restriction.
            {%{"post" => []}, %{}, true},
            {%{}, %{"post" => ["title"]}, false},
            {%{"post" => ["title"]}, %{"page" => ["title"]}, true},
            {%{"post" => ["title"]}, %{"post" => ["title", "slug"]}, true},
            {%{"post" => ["title", "slug"]}, %{"post" => ["slug"]}, false},
            {%{"post" => ["custom_fields"]}, %{"post" => ["custom_fields.a"]}, false},
            {%{"post" => ["custom_fields.a"]}, %{"post" => ["custom_fields"]}, true},
            {%{"post" => ["custom_fields.g"]}, %{"post" => ["custom_fields.g.s"]}, false},
            {%{"post" => ["custom_fields.g"]}, %{"post" => ["custom_fields.gs"]}, true}
          ] do
        assert widened?(old, new) == widened, "#{inspect(old)} -> #{inspect(new)}"
      end
    end
  end

  describe "member_field_grants_changed (#4031)" do
    defp member_events(user, org_id \\ nil),
      do: Enum.filter(events(org_id, :member_field_grants_changed), &(&1.target_id == user.id))

    defp membership!(attrs, opts) do
      Accounts.create_org_membership!(
        Map.merge(%{organization_id: default_org(), role: :editor}, attrs),
        opts
      )
    end

    test "adding, editing and removing a membership with grants each record counts and no names" do
      admin = user(:admin)
      subject = user(:viewer)
      opts = [actor: admin, context: ctx()]

      membership =
        membership!(%{user_id: subject.id, field_grants: %{"post" => ["title", "slug"]}}, opts)

      membership =
        Accounts.update_org_membership!(
          membership,
          %{
            field_grants: %{"post" => ["title", "custom_fields.summary"]},
            field_read_grants: %{"page" => []}
          },
          opts
        )

      assert :ok = Accounts.remove_org_membership(membership, opts)

      assert [created, updated, deleted] = events = member_events(subject)

      assert created.metadata == %{
               "change" => "created",
               "added" => 2,
               "removed" => 0,
               "write_types" => 1,
               "read_types" => 0,
               "widened" => false,
               "level" => "site"
             }

      assert updated.metadata == %{
               "change" => "updated",
               "added" => 1,
               "removed" => 1,
               "write_types" => 1,
               "read_types" => 1,
               "widened" => true,
               "level" => "site"
             }

      assert deleted.metadata == %{
               "change" => "deleted",
               "added" => 0,
               "removed" => 2,
               "write_types" => 1,
               "read_types" => 1,
               "level" => "site"
             }

      for event <- events do
        assert event.actor_id == admin.id
        assert event.target_type == "user"
        assert_request(event)
        refute inspect(event.metadata) =~ ~r/post|page|title|summary|slug/
      end
    end

    test "a write that leaves both maps as they were records nothing" do
      admin = user(:admin)
      subject = user(:viewer)
      opts = [actor: admin]
      plain = membership!(%{user_id: subject.id}, opts)
      plain = Accounts.update_org_membership!(plain, %{role: :viewer}, opts)
      :ok = Accounts.remove_org_membership(plain, opts)
      assert member_events(subject) == []

      membership =
        membership!(%{user_id: subject.id, field_grants: %{"post" => ["title", "slug"]}}, opts)

      membership =
        Accounts.update_org_membership!(
          membership,
          %{role: :viewer, field_grants: %{"post" => ["slug", "title"]}},
          opts
        )

      Accounts.update_org_membership!(membership, %{editable_types: ["post"]}, opts)
      assert [%{metadata: %{"change" => "created"}}] = member_events(subject)
    end

    test "a create that met the membership already there records nothing" do
      subject = user(:viewer)
      member!(subject, default_org(), :editor)

      Accounts.create_org_membership!(
        %{
          user_id: subject.id,
          organization_id: default_org(),
          field_grants: %{"post" => ["title"]}
        },
        actor: user(:admin),
        upsert?: true,
        upsert_identity: :unique_membership,
        upsert_fields: []
      )

      assert member_events(subject) == []
    end

    test "widened is judged against what the custom role and the account leave" do
      admin = user(:admin)
      opts = [actor: admin]

      role =
        Accounts.create_role!(
          %{
            name: "Narrow #{uniq()}",
            org_id: default_org(),
            field_grants: %{"post" => ["title"]}
          },
          opts
        )

      subject =
        Accounts.manage_user_access!(
          user(:viewer),
          %{field_grants: %{"page" => ["title"], "post" => ["title", "slug", "excerpt"]}},
          opts
        )

      membership = membership!(%{user_id: subject.id, role_id: role.id}, opts)

      # {the membership's own grants, whether they widen on the step before}
      for {grants, widened} <- [
            # Takes the place of the role's narrower entry.
            {%{"post" => ["title", "slug"]}, true},
            # Back to the role's entry: narrower, though the membership lost one.
            {%{}, false},
            # The account's entry for a type the role says nothing about.
            {%{"page" => ["title", "slug"]}, true},
            {%{"page" => []}, false},
            {%{}, true},
            # A type nobody restricted: an entry can only narrow it.
            {%{"other" => ["title"]}, false},
            {%{}, true}
          ],
          reduce: membership do
        membership ->
          seen = length(member_events(subject))
          updated = Accounts.update_org_membership!(membership, %{field_grants: grants}, opts)
          assert [event] = subject |> member_events() |> Enum.drop(seen)
          assert event.metadata["widened"] == widened, inspect(grants)
          updated
      end
    end

    test "assigning a custom role in the same save does not count as the grants widening" do
      opts = [actor: user(:admin)]
      subject = user(:viewer)

      wide =
        Accounts.create_role!(
          %{
            name: "Wide #{uniq()}",
            org_id: default_org(),
            field_grants: %{"post" => ["title", "slug"]}
          },
          opts
        )

      membership =
        membership!(%{user_id: subject.id, field_grants: %{"page" => ["title"]}}, opts)

      Accounts.update_org_membership!(
        membership,
        %{role_id: wide.id, field_grants: %{"page" => ["title"], "post" => ["title"]}},
        opts
      )

      assert [_created, %{metadata: %{"widened" => false}}] = member_events(subject)
    end

    @tag :console_host_declared
    test "an account's own grants are recorded in the site the request ran in" do
      admin = user(:admin)
      subject = user(:editor)
      other = org("member-grants")

      subject =
        Accounts.manage_user_access!(subject, %{field_grants: %{"post" => ["title"]}},
          actor: admin,
          context: ctx(other.id)
        )

      # A page's tenant may be the organization itself, not its id.
      Accounts.manage_user_access!(subject, %{field_grants: %{}}, actor: admin, tenant: other)

      assert member_events(subject) == []
      assert [event, _removed] = member_events(subject, other.id)
      assert event.actor_id == admin.id
      assert_request(event)

      assert event.metadata == %{
               "change" => "updated",
               "added" => 1,
               "removed" => 0,
               "write_types" => 1,
               "read_types" => 0,
               "widened" => false,
               "level" => "platform"
             }
    end

    test "an account's grants written from code, naming no site, land in the default site's log" do
      subject = user(:editor)

      Accounts.manage_user_access!(subject, %{field_grants: %{"post" => ["title"]}},
        authorize?: false
      )

      assert [%{actor_id: nil, metadata: %{"level" => "platform"}}] = member_events(subject)

      Accounts.manage_user_access!(subject, %{role: :viewer}, authorize?: false)
      assert [_one] = member_events(subject)
    end

    @tag :console_host_declared
    test "a membership of another site is logged there, not where the admin is" do
      other = org("member-grants-#{uniq()}")
      subject = user(:viewer)

      membership!(
        %{user_id: subject.id, organization_id: other.id, field_grants: %{"post" => []}},
        actor: user(:admin),
        context: ctx()
      )

      assert [_event] = member_events(subject, other.id)
      assert member_events(subject) == []
    end

    test "a refused editor changes nothing and records nothing" do
      subject = user(:viewer)
      membership = member!(subject, default_org(), :editor)

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.update_org_membership(
                 membership,
                 %{field_grants: %{"post" => ["title"]}},
                 actor: user(:editor)
               )

      assert member_events(subject) == []
    end

    test "rolls back with the grants" do
      subject = user(:viewer)
      membership = member!(subject, default_org(), :editor)

      KilnCMS.Repo.transaction(fn ->
        Accounts.update_org_membership!(membership, %{field_grants: %{"post" => ["title"]}},
          actor: user(:admin)
        )

        assert [_event] = member_events(subject)
        KilnCMS.Repo.rollback(:undo)
      end)

      assert member_events(subject) == []
    end
  end

  describe "member_custom_role_changed (#4042)" do
    defp custom_role_events(user, org_id \\ nil),
      do: Enum.filter(events(org_id, :member_custom_role_changed), &(&1.target_id == user.id))

    defp custom_role!(org_id \\ nil) do
      Accounts.create_role!(
        %{name: "Secret desk #{uniq()}", org_id: org_id || default_org()},
        authorize?: false
      )
    end

    defp holder!(role, org_id \\ nil) do
      subject = user(:viewer)

      membership =
        subject
        |> member!(org_id || default_org(), :editor)
        |> Ash.Seed.update!(%{role_id: role.id})

      {subject, membership}
    end

    test "assigned, replaced and taken away each record who, whom and the ids, never a name" do
      admin = user(:admin)
      subject = user(:viewer)
      membership = member!(subject, default_org(), :editor)
      {first, second} = {custom_role!(), custom_role!()}
      opts = [actor: admin, context: ctx()]

      membership = Accounts.update_org_membership!(membership, %{role_id: first.id}, opts)
      membership = Accounts.update_org_membership!(membership, %{role_id: second.id}, opts)
      Accounts.update_org_membership!(membership, %{role_id: nil}, opts)

      events = custom_role_events(subject)

      assert Enum.map(events, & &1.metadata) == [
               %{"change" => "assigned", "role_id" => first.id},
               %{
                 "change" => "changed",
                 "role_id" => second.id,
                 "previous_role_id" => first.id
               },
               %{"change" => "removed", "previous_role_id" => second.id}
             ]

      for event <- events do
        assert event.actor_id == admin.id
        assert event.target_type == "user"
        assert_request(event)
        refute inspect(event, limit: :infinity, printable_limit: :infinity) =~ "Secret desk"
      end
    end

    test "a membership added with a custom role, and one removed, are recorded" do
      admin = user(:admin)
      subject = user(:viewer)
      role = custom_role!()
      opts = [actor: admin, context: ctx()]

      membership =
        Accounts.create_org_membership!(
          %{
            user_id: subject.id,
            organization_id: default_org(),
            role: :editor,
            role_id: role.id
          },
          opts
        )

      assert :ok = Accounts.remove_org_membership(membership, opts)

      assert [assigned, removed] = custom_role_events(subject)
      assert assigned.metadata == %{"change" => "assigned", "role_id" => role.id}

      assert removed.metadata == %{
               "change" => "removed",
               "previous_role_id" => role.id,
               "via" => "membership_removed"
             }

      assert removed.actor_id == admin.id
      assert_request(removed)
    end

    test "a write that leaves the custom role as it was records nothing" do
      opts = [actor: user(:admin)]
      {subject, membership} = holder!(custom_role!())

      membership =
        Accounts.update_org_membership!(
          membership,
          %{role: :viewer, role_id: membership.role_id},
          opts
        )

      Accounts.update_org_membership!(membership, %{editable_types: ["post"]}, opts)
      assert custom_role_events(subject) == []

      plain = user(:viewer)
      plain_membership = member!(plain, default_org(), :editor)
      assert :ok = Accounts.remove_org_membership(plain_membership, opts)
      assert custom_role_events(plain) == []
    end

    test "a create that met the membership already there records nothing" do
      subject = user(:viewer)
      member!(subject, default_org(), :editor)

      Accounts.create_org_membership!(
        %{user_id: subject.id, organization_id: default_org(), role_id: custom_role!().id},
        actor: user(:admin),
        upsert?: true,
        upsert_identity: :unique_membership,
        upsert_fields: []
      )

      assert custom_role_events(subject) == []
    end

    test "a stale copy neither misnames the previous role nor records a change that was none" do
      opts = [actor: user(:admin)]
      subject = user(:viewer)
      stale = member!(subject, default_org(), :editor)
      {first, second} = {custom_role!(), custom_role!()}

      Accounts.update_org_membership!(stale, %{role_id: first.id}, opts)
      # Already so, whatever the copy says.
      Accounts.update_org_membership!(stale, %{role_id: first.id}, opts)
      assert [_assigned] = custom_role_events(subject)

      Accounts.update_org_membership!(stale, %{role_id: second.id}, opts)
      assert :ok = Accounts.remove_org_membership(stale, opts)

      assert [_assigned, changed, removed] = custom_role_events(subject)
      assert changed.metadata["previous_role_id"] == first.id
      assert removed.metadata["previous_role_id"] == second.id
    end

    test "deleting the role records one event for each member who held it" do
      admin = user(:admin)
      {role, other} = {custom_role!(), custom_role!()}
      {one, membership} = holder!(role)
      {two, _membership} = holder!(role)
      {bystander, _membership} = holder!(other)

      assert :ok = Accounts.destroy_role(role, actor: admin, context: ctx())

      assert Accounts.get_org_membership!(one.id, membership.organization_id, authorize?: false).role_id ==
               nil

      for subject <- [one, two] do
        assert [event] = custom_role_events(subject)

        assert event.metadata == %{
                 "change" => "removed",
                 "previous_role_id" => role.id,
                 "via" => "role_deleted"
               }

        assert event.actor_id == admin.id
        assert event.target_type == "user"
        assert_request(event)
      end

      assert custom_role_events(bystander) == []
    end

    test "deleting the role does not put an erased holder's id back in the log" do
      admin = user(:admin)
      role = custom_role!()
      {erased, membership} = holder!(role)
      Accounts.anonymize_user!(erased, actor: admin)

      assert Ash.reload!(membership, authorize?: false).role_id == role.id
      assert :ok = Accounts.destroy_role(role, actor: admin, context: ctx())

      assert custom_role_events(erased) == []

      assert [event] =
               Enum.filter(
                 events(nil, :member_custom_role_changed),
                 &(&1.metadata["previous_role_id"] == role.id)
               )

      assert event.target_id == nil
      assert event.target_type == nil
      assert event.actor_id == admin.id
    end

    test "an event that can't be written keeps the role and its members as they were" do
      admin = user(:admin)
      role = custom_role!()
      {subject, membership} = holder!(role)

      Security.with_actor(nil, fn ->
        assert {:error, _} = Accounts.destroy_role(role, actor: admin)

        assert {:error, _} =
                 Accounts.update_org_membership(membership, %{role_id: nil}, actor: admin)
      end)

      assert Accounts.get_role!(role.id, authorize?: false).id == role.id

      assert Accounts.get_org_membership!(subject.id, default_org(), authorize?: false).role_id ==
               role.id

      assert custom_role_events(subject) == []
    end

    test "a refused editor changes nothing and records nothing" do
      editor = user(:editor)
      role = custom_role!()
      {subject, membership} = holder!(role)

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.update_org_membership(membership, %{role_id: nil}, actor: editor)

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.remove_org_membership(membership, actor: editor)

      assert {:error, %Ash.Error.Forbidden{}} = Accounts.destroy_role(role, actor: editor)
      assert custom_role_events(subject) == []
    end

    @tag :console_host_declared
    test "a membership of another site is logged there, not where the admin is" do
      other = org("custom-role-#{uniq()}")
      opts = [actor: user(:admin), context: ctx()]
      {edited, membership} = holder!(custom_role!(other.id), other.id)
      Accounts.update_org_membership!(membership, %{role_id: nil}, opts)

      role = custom_role!(other.id)
      {held, _membership} = holder!(role, other.id)
      assert :ok = Accounts.destroy_role(role, opts)

      for subject <- [edited, held] do
        assert [_event] = custom_role_events(subject, other.id)
        assert custom_role_events(subject) == []
      end
    end
  end

  describe "webhook_endpoint_changed (#3800, #4031, #4042)" do
    @secret_url "https://hooks.example.test/services/T0SECRET/B0SECRET/first-token"
    @other_url "https://elsewhere.example.test/services/T0SECRET/B0SECRET/second-token"

    defp endpoint_events(endpoint) do
      Enum.filter(events(nil, :webhook_endpoint_changed), &(&1.target_id == endpoint.id))
    end

    test "adding, re-pointing and deleting an endpoint are recorded, never its URL or secret" do
      admin = user(:admin)
      opts = [actor: admin, tenant: default_org(), context: ctx()]

      endpoint = CMS.create_webhook_endpoint!(%{url: @secret_url}, opts)
      endpoint = CMS.update_webhook_endpoint!(endpoint, %{url: @other_url}, opts)
      assert :ok = CMS.destroy_webhook_endpoint(endpoint, opts)

      events = endpoint_events(endpoint)

      # The default events include `form.submitted`, which each new URL gets.
      assert Enum.map(events, & &1.metadata) == [
               %{"change" => "created", "format" => "kiln", "form_events" => "form.submitted"},
               %{"change" => "repointed", "format" => "kiln", "form_events" => "form.submitted"},
               %{"change" => "removed", "format" => "kiln"}
             ]

      secret = CMS.WebhookEndpoint.secret(endpoint)

      for event <- events do
        assert event.actor_id == admin.id
        assert event.target_type == "webhook_endpoint"
        assert_request(event)
        stored = inspect(event, limit: :infinity, printable_limit: :infinity)
        refute stored =~ "example.test"
        refute stored =~ "token"
        refute stored =~ secret
      end
    end

    test "a Slack endpoint is recorded with its format" do
      endpoint =
        CMS.create_webhook_endpoint!(%{url: @secret_url, format: :slack},
          actor: user(:admin),
          tenant: default_org()
        )

      assert [%{metadata: %{"change" => "created", "format" => "slack"}}] =
               endpoint_events(endpoint)
    end

    defp webhook!(attrs, opts),
      do: CMS.create_webhook_endpoint!(Map.merge(%{url: @secret_url}, attrs), opts)

    # What an update of `endpoint` recorded: its metadata, or nil for nothing.
    defp update_metadata(endpoint, attrs, opts) do
      seen = length(endpoint_events(endpoint))
      updated = CMS.update_webhook_endpoint!(endpoint, attrs, opts)

      case endpoint |> endpoint_events() |> Enum.drop(seen) do
        [] -> {updated, nil}
        [event] -> {updated, event.metadata}
      end
    end

    test "switching it off and on, and changing its events, are recorded" do
      opts = [actor: user(:admin), tenant: default_org()]
      endpoint = webhook!(%{events: ["post.published", "page.published"]}, opts)

      {endpoint, metadata} = update_metadata(endpoint, %{active: false}, opts)
      assert metadata == %{"change" => "updated", "format" => "kiln", "enabled" => false}

      {endpoint, metadata} = update_metadata(endpoint, %{active: true}, opts)
      assert metadata == %{"change" => "updated", "format" => "kiln", "enabled" => true}

      {_endpoint, metadata} =
        update_metadata(endpoint, %{events: ["post.published", "post.updated"]}, opts)

      assert metadata == %{
               "change" => "updated",
               "format" => "kiln",
               "added" => 1,
               "removed" => 1
             }
    end

    test "the events that carry unpublished content are named when it starts receiving them" do
      opts = [actor: user(:admin), tenant: default_org()]

      endpoint = webhook!(%{events: ["post.published", "post.in_review"]}, opts)

      assert [%{metadata: created}] = endpoint_events(endpoint)

      assert created == %{
               "change" => "created",
               "format" => "kiln",
               "unpublished_events" => "post.in_review"
             }

      {endpoint, metadata} =
        update_metadata(
          endpoint,
          %{events: ["post.published", "post.in_review", "post.created", "page.created"]},
          opts
        )

      assert metadata == %{
               "change" => "updated",
               "format" => "kiln",
               "added" => 2,
               "removed" => 0,
               "unpublished_events" => "page.created,post.created"
             }

      # Off, it receives none; a subscription made meanwhile counts when it is
      # switched on.
      {endpoint, metadata} = update_metadata(endpoint, %{active: false}, opts)
      refute Map.has_key?(metadata, "unpublished_events")

      {endpoint, metadata} =
        update_metadata(endpoint, %{events: ["post.published", "post.in_review"]}, opts)

      refute Map.has_key?(metadata, "unpublished_events")

      {endpoint, metadata} = update_metadata(endpoint, %{active: true}, opts)
      assert metadata["unpublished_events"] == "post.in_review"

      {_endpoint, metadata} = update_metadata(endpoint, %{events: ["post.published"]}, opts)

      assert metadata == %{
               "change" => "updated",
               "format" => "kiln",
               "added" => 0,
               "removed" => 1
             }
    end

    test "form.submitted is named when the URL starts receiving it (#4042)" do
      opts = [actor: user(:admin), tenant: default_org()]
      endpoint = webhook!(%{events: ["post.published"]}, opts)
      assert [%{metadata: created}] = endpoint_events(endpoint)
      refute Map.has_key?(created, "form_events")

      # {the save, what it names}
      for {attrs, form, unpublished} <- [
            {%{events: ["post.published", "form.submitted", "post.created"]}, "form.submitted",
             "post.created"},
            {%{events: ["post.updated", "form.submitted", "post.created"]}, nil, nil},
            {%{active: false}, nil, nil},
            {%{active: true}, "form.submitted", "post.created"},
            {%{url: @other_url}, "form.submitted", "post.created"},
            {%{events: ["post.updated"]}, nil, nil}
          ],
          reduce: endpoint do
        endpoint ->
          {endpoint, metadata} = update_metadata(endpoint, attrs, opts)
          assert metadata["form_events"] == form, inspect(attrs)
          assert metadata["unpublished_events"] == unpublished, inspect(attrs)
          endpoint
      end
    end

    test "an endpoint created switched off names no unpublished events" do
      endpoint =
        webhook!(%{active: false, events: ["post.created", "form.submitted"]},
          actor: user(:admin),
          tenant: default_org()
        )

      assert [%{metadata: metadata}] = endpoint_events(endpoint)
      assert metadata == %{"change" => "created", "format" => "kiln"}
    end

    test "another URL and other events in one save are one event" do
      opts = [actor: user(:admin), tenant: default_org()]
      endpoint = webhook!(%{events: ["post.published"]}, opts)

      {_endpoint, metadata} =
        update_metadata(
          endpoint,
          %{url: @other_url, active: false, events: ["post.published", "post.created"]},
          opts
        )

      assert metadata == %{
               "change" => "repointed",
               "format" => "kiln",
               "added" => 1,
               "removed" => 0,
               "enabled" => false
             }
    end

    test "another URL names the unpublished events its new receiver gets" do
      opts = [actor: user(:admin), tenant: default_org()]
      endpoint = webhook!(%{events: ["post.published", "post.created"]}, opts)

      {_endpoint, metadata} = update_metadata(endpoint, %{url: @other_url}, opts)

      assert metadata == %{
               "change" => "repointed",
               "format" => "kiln",
               "unpublished_events" => "post.created"
             }
    end

    test "a save from a page read before the pipeline switched it off is not blamed for that" do
      opts = [actor: user(:admin), tenant: default_org()]
      stale = webhook!(%{events: ["post.published"]}, opts)

      Ash.Seed.update!(stale, %{active: false, auto_disabled_at: DateTime.utc_now()})

      {_updated, metadata} =
        update_metadata(stale, %{active: true, events: ["post.published", "post.updated"]}, opts)

      refute CMS.get_webhook_endpoint!(stale.id, opts).active

      assert metadata == %{
               "change" => "updated",
               "format" => "kiln",
               "added" => 1,
               "removed" => 0
             }
    end

    test "saving what it already has records nothing more" do
      opts = [actor: user(:admin), tenant: default_org()]
      endpoint = webhook!(%{events: ["post.published", "page.published"]}, opts)

      for attrs <- [
            %{url: @secret_url},
            %{active: true},
            %{events: ["page.published", "post.published"]},
            %{events: ["page.published", "post.published", "post.published"]}
          ] do
        assert {_endpoint, nil} = update_metadata(endpoint, attrs, opts)
      end
    end

    test "the pipeline switching a failing endpoint off is not a person's change" do
      endpoint =
        webhook!(%{events: ["post.published"]}, actor: user(:admin), tenant: default_org())

      endpoint =
        Enum.reduce(1..KilnCMS.Webhooks.auto_disable_after(), endpoint, fn _n, endpoint ->
          CMS.record_webhook_failure!(endpoint,
            actor: KilnCMS.Webhooks.system(),
            tenant: default_org()
          )
        end)

      refute endpoint.active
      assert [%{metadata: %{"change" => "created"}}] = endpoint_events(endpoint)

      {_endpoint, metadata} =
        update_metadata(endpoint, %{active: true}, actor: user(:admin), tenant: default_org())

      assert metadata["enabled"] == true
    end

    test "a refused write records nothing" do
      endpoint =
        CMS.create_webhook_endpoint!(%{url: @secret_url},
          actor: user(:admin),
          tenant: default_org()
        )

      opts = [actor: user(:editor), tenant: default_org()]

      assert {:error, _} = CMS.create_webhook_endpoint(%{url: @other_url}, opts)
      assert {:error, _} = CMS.update_webhook_endpoint(endpoint, %{url: @other_url}, opts)
      assert {:error, _} = CMS.destroy_webhook_endpoint(endpoint, opts)

      assert [%{metadata: %{"change" => "created"}}] = events(nil, :webhook_endpoint_changed)
    end
  end
end
