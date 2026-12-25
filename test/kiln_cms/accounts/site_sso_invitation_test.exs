defmodule KilnCMS.Accounts.SiteSsoInvitationTest do
  @moduledoc """
  A site's own provider honours a live invitation to that site (#2450,
  `KilnCMS.Accounts.SiteSso.Admission`, rule 5): an address with no account
  and a live invitation gets an account and the membership the invitation
  names, in both registration modes and without the approval queue, and the
  invitation is consumed. An address whose invitation is expired, revoked,
  for another site, or an `:admin` one whose sender is no longer a platform
  admin is refused exactly as an uninvited one, so the answer tells nobody
  which addresses are invited.

  `async: false`: most tests turn `:registration_enabled` off, which is
  VM-global and read by every registration path (#2380).
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.SiteSso.Admission
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.SiteSsoFixtures, as: F

  @moduletag :capture_log
  @moduletag :console_host_declared

  setup do
    org = KilnCMS.OrgFixtures.org("sso-invite")
    other = KilnCMS.OrgFixtures.org("sso-invite-other")
    domain = F.unique_domain()
    F.provider!(org)
    F.domain!(org, domain, verified: true)
    %{org: org, other: other, domain: domain, platform_admin: user!(:admin)}
  end

  defp uniq, do: System.unique_integer([:positive])

  defp user!(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "ssoi-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password1234!"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp member!(user, org, role),
    do:
      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: user.id,
        organization_id: org.id,
        role: role
      })

  defp site_admin!(org) do
    admin = user!(:viewer)
    member!(admin, org, :admin)
    admin
  end

  defp invitation!(org, email, sender, attrs \\ %{}) do
    Ash.Seed.seed!(
      Invitation,
      Map.merge(
        %{
          organization_id: org.id,
          email: email,
          role: :editor,
          invited_by_id: sender.id,
          token_hash: Invitations.hash(Invitations.generate_token()),
          expires_at: Invitations.expiry(),
          last_sent_at: DateTime.utc_now(),
          sent_count: 1
        },
        attrs
      )
    )
  end

  defp claims(email), do: %{"email" => email, "email_verified" => true, "sub" => "s-#{uniq()}"}

  defp invite_only! do
    previous = Application.fetch_env(:kiln_cms, :registration_enabled)
    Application.put_env(:kiln_cms, :registration_enabled, false)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:kiln_cms, :registration_enabled, value)
        :error -> Application.delete_env(:kiln_cms, :registration_enabled)
      end
    end)
  end

  defp still_there?(invitation),
    do: Enum.any?(Accounts.list_invitations!(authorize?: false), &(&1.id == invitation.id))

  defp no_account?(email),
    do: match?({:error, _}, Accounts.get_user_by_email(email, authorize?: false))

  defp events(org, platform_admin, type) do
    KilnCMS.Security.list_events!(actor: platform_admin, tenant: org.id, page: [limit: 200])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == type))
  end

  test "the custom role the invitation names is in the site's log (#4042)",
       %{org: org, domain: domain, platform_admin: platform_admin} do
    role = Accounts.create_role!(%{name: "Desk", org_id: org.id}, actor: platform_admin)
    email = "desk@#{domain}"
    invitation!(org, email, platform_admin, %{role_id: role.id})

    assert {:ok, user} = Admission.admit(org.id, claims(email))

    assert [event] = events(org, platform_admin, :member_custom_role_changed)
    assert event.target_id == user.id
    assert event.metadata == %{"change" => "assigned", "role_id" => role.id}
  end

  describe "under invite-only" do
    setup do
      invite_only!()
      :ok
    end

    test "an invited address gets an account and the invited tier, and the invitation is consumed",
         %{org: org, domain: domain, platform_admin: platform_admin} do
      email = "invited@#{domain}"
      invitation = invitation!(org, email, site_admin!(org))

      assert {:ok, user} = Admission.admit(org.id, claims(email))
      assert is_binary(user.__metadata__.token)

      org_id = org.id

      # Rule 3 holds: this site's membership and nothing else.
      assert [%{organization_id: ^org_id, status: :active, role: :editor}] =
               Accounts.list_memberships_for_user!(user.id, authorize?: false)

      refute still_there?(invitation)

      assert [event] = events(org, platform_admin, :invitation_accepted)
      assert event.metadata == %{"outcome" => "joined", "role" => "editor", "via" => "sso"}
      assert event.actor_id == user.id
      assert event.target_id == invitation.id

      reloaded = Accounts.get_user!(user.id, authorize?: false)
      refute is_nil(reloaded.confirmed_at)
    end

    test "an :admin invitation from a standing platform admin gives the admin tier",
         %{org: org, domain: domain, platform_admin: platform_admin} do
      email = "invited-admin@#{domain}"
      invitation!(org, email, platform_admin, %{role: :admin})

      assert {:ok, user} = Admission.admit(org.id, claims(email))

      assert [%{status: :active, role: :admin}] =
               Accounts.list_memberships_for_user!(user.id, authorize?: false)
    end

    test "uninvited, expired, revoked, another site's and a demoted sender's are refused alike",
         %{org: org, other: other, domain: domain, platform_admin: platform_admin} do
      uninvited = "nobody@#{domain}"

      expired = "expired@#{domain}"

      expired_invitation =
        invitation!(org, expired, platform_admin, %{
          expires_at: DateTime.add(DateTime.utc_now(), -1, :minute)
        })

      revoked = "revoked@#{domain}"
      revoked_invitation = invitation!(org, revoked, platform_admin)
      :ok = Accounts.revoke_invitation(revoked_invitation, actor: platform_admin)

      elsewhere = "elsewhere@#{domain}"
      elsewhere_invitation = invitation!(other, elsewhere, platform_admin)

      demoted_sender = user!(:admin)
      demoted = "demoted@#{domain}"
      demoted_invitation = invitation!(org, demoted, demoted_sender, %{role: :admin})
      Ash.Seed.update!(demoted_sender, %{role: :viewer})

      for email <- [uninvited, expired, revoked, elsewhere, demoted] do
        assert {:error, :registration_disabled} == Admission.admit(org.id, claims(email)),
               "#{email} should be refused as an uninvited address is"

        assert no_account?(email)
      end

      # Refused, not consumed.
      assert still_there?(expired_invitation)
      assert still_there?(elsewhere_invitation)
      assert still_there?(demoted_invitation)
      assert events(org, platform_admin, :invitation_accepted) == []
    end

    test "rule 3 still refuses an existing account with access elsewhere, invitation or not",
         %{org: org, other: other, domain: domain, platform_admin: platform_admin} do
      email = "holder@#{domain}"
      holder = user!(:viewer, %{email: email})
      member!(holder, other, :editor)
      invitation = invitation!(org, email, platform_admin)

      assert {:error, :access_elsewhere} = Admission.admit(org.id, claims(email))
      assert still_there?(invitation)
    end

    test "an existing account is admitted as before, and its invitation is left for the link",
         %{org: org, domain: domain, platform_admin: platform_admin} do
      email = "known@#{domain}"
      known = user!(:viewer, %{email: email})
      member!(known, org, :viewer)
      invitation = invitation!(org, email, platform_admin)

      assert {:ok, signed_in} = Admission.admit(org.id, claims(email))
      assert signed_in.id == known.id

      assert [%{role: :viewer}] =
               Accounts.list_memberships_for_user!(known.id, authorize?: false)

      assert still_there?(invitation)
    end
  end

  test "approval for the site's new accounts does not queue an invited address",
       %{org: org, domain: domain, platform_admin: platform_admin} do
    invite_only!()

    CMS.save_site_registration!(%{approval_for_site_sso: true},
      actor: user!(:admin),
      tenant: org.id
    )

    email = "invited-approval@#{domain}"
    invitation = invitation!(org, email, platform_admin)

    assert {:ok, user} = Admission.admit(org.id, claims(email))

    assert [%{status: :active, role: :editor}] =
             Accounts.list_memberships_for_user!(user.id, authorize?: false)

    refute still_there?(invitation)
    assert events(org, platform_admin, :registration_queued) == []
  end

  test "under open registration an invited address gets the invited tier, not :viewer",
       %{org: org, domain: domain, platform_admin: platform_admin} do
    email = "invited-open@#{domain}"
    invitation = invitation!(org, email, site_admin!(org))

    assert {:ok, user} = Admission.admit(org.id, claims(email))

    assert [%{status: :active, role: :editor}] =
             Accounts.list_memberships_for_user!(user.id, authorize?: false)

    refute still_there?(invitation)

    assert [%{metadata: %{"via" => "sso"}}] =
             events(org, platform_admin, :invitation_accepted)
  end

  test "an invitation that no longer qualifies falls back to the open-registration rules",
       %{org: org, domain: domain} do
    demoted_sender = user!(:admin)
    email = "fallback-open@#{domain}"
    invitation = invitation!(org, email, demoted_sender, %{role: :admin})
    Ash.Seed.update!(demoted_sender, %{role: :viewer})

    assert {:ok, user} = Admission.admit(org.id, claims(email))

    assert [%{status: :active, role: :viewer}] =
             Accounts.list_memberships_for_user!(user.id, authorize?: false)

    assert still_there?(invitation)
  end
end
