defmodule KilnCMS.Accounts.SsoInvitationTest do
  @moduledoc """
  The operator's provider and invitations (#2450,
  `KilnCMS.Accounts.Changes.RegisterWithSso`): under invite-only, an unknown
  address with a live invitation a standing platform admin sent gets an
  account, and every such invitation is honoured and consumed. A site
  admin's invitation, an expired or revoked one, or an `:admin` one whose
  sender was demoted admits nobody, with the same refusal as an uninvited
  address. Open registration and known accounts (an unconfirmed one taken
  over included) are unchanged: their invitations stay live for the link.

  `async: false`: most tests turn `:registration_enabled` off, which is
  VM-global and read by every registration path (#2380).
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.User

  @moduletag :capture_log
  @moduletag :console_host_declared

  setup do
    %{
      site: KilnCMS.OrgFixtures.org("sso-op-invite"),
      other: KilnCMS.OrgFixtures.org("sso-op-invite-other"),
      platform_admin: user!(:admin)
    }
  end

  defp uniq, do: System.unique_integer([:positive])
  defp email, do: "sso-op-#{uniq()}@example.com"

  defp user!(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: email(),
          hashed_password: Bcrypt.hash_pwd_salt("password1234!"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp site_admin!(org) do
    admin = user!(:viewer)

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      user_id: admin.id,
      organization_id: org.id,
      role: :admin
    })

    admin
  end

  defp invitation!(org, address, sender, attrs \\ %{}) do
    Ash.Seed.seed!(
      Invitation,
      Map.merge(
        %{
          organization_id: org.id,
          email: address,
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

  defp register(address, extra \\ %{}),
    do: address |> register_changeset(extra) |> Ash.create()

  # Built, not run: the invite-only gate decides when the changeset is built.
  defp register_changeset(address, extra \\ %{}) do
    info =
      Map.merge(
        %{"email" => address, "email_verified" => true, "sub" => "sub-#{uniq()}"},
        extra
      )

    Ash.Changeset.for_create(
      User,
      :register_with_sso,
      %{user_info: info, oauth_tokens: %{"access_token" => "tok"}},
      context: %{private: %{ash_authentication?: true}}
    )
  end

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

  defp no_account?(address),
    do: match?({:error, _}, Accounts.get_user_by_email(address, authorize?: false))

  # What the caller is told, without the stacktrace each error carries.
  defp refusal(%Ash.Error.Invalid{errors: errors}),
    do: Enum.map(errors, &{&1.__struct__, &1.field, &1.message})

  defp memberships(user),
    do:
      user.id
      |> Accounts.list_memberships_for_user!(authorize?: false)
      |> Enum.map(&{&1.organization_id, &1.status, &1.role})
      |> Enum.sort()

  defp accepted(org, platform_admin) do
    KilnCMS.Security.list_events!(actor: platform_admin, tenant: org.id, page: [limit: 200])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :invitation_accepted))
  end

  describe "under invite-only" do
    setup do
      invite_only!()
      :ok
    end

    test "a platform admin's invitation admits, at the invited tier, and is consumed",
         %{site: site, platform_admin: platform_admin} do
      address = email()
      invitation = invitation!(site, address, platform_admin)

      assert {:ok, user} = register(address)
      assert user.role == :viewer
      assert memberships(user) == [{site.id, :active, :editor}]
      refute still_there?(invitation)

      reloaded = Accounts.get_user!(user.id, authorize?: false)
      refute is_nil(reloaded.confirmed_at)

      assert [event] = accepted(site, platform_admin)
      assert event.metadata == %{"outcome" => "joined", "role" => "editor", "via" => "sso"}
      assert event.actor_id == user.id
      assert event.target_id == invitation.id
    end

    test "two platform admins' invitations on two sites are both honoured",
         %{site: site, other: other, platform_admin: platform_admin} do
      address = email()
      first = invitation!(site, address, platform_admin)
      second = invitation!(other, address, user!(:admin), %{role: :viewer})

      assert {:ok, user} = register(address)

      assert memberships(user) ==
               Enum.sort([{site.id, :active, :editor}, {other.id, :active, :viewer}])

      refute still_there?(first)
      refute still_there?(second)
    end

    test "beside a platform admin's invitation, a site admin's is left for its link",
         %{site: site, other: other, platform_admin: platform_admin} do
      address = email()
      honoured = invitation!(site, address, platform_admin)
      left = invitation!(other, address, site_admin!(other))

      assert {:ok, user} = register(address)
      assert memberships(user) == [{site.id, :active, :editor}]
      refute still_there?(honoured)
      assert still_there?(left)
    end

    test "uninvited, expired, revoked, a demoted sender's and a site admin's are refused alike",
         %{site: site, platform_admin: platform_admin} do
      assert {:error, uninvited_error} = register(uninvited = email())
      refusal = refusal(uninvited_error)

      assert [{Ash.Error.Changes.InvalidAttribute, :email, "self-registration is disabled" <> _}] =
               refusal

      assert no_account?(uninvited)

      expired = email()

      expired_invitation =
        invitation!(site, expired, platform_admin, %{
          expires_at: DateTime.add(DateTime.utc_now(), -1, :minute)
        })

      revoked = email()
      revoked_invitation = invitation!(site, revoked, platform_admin)
      :ok = Accounts.revoke_invitation(revoked_invitation, actor: platform_admin)

      demoted_sender = user!(:admin)
      demoted = email()
      demoted_invitation = invitation!(site, demoted, demoted_sender, %{role: :admin})
      Ash.Seed.update!(demoted_sender, %{role: :viewer})

      site_admins = email()
      site_admins_invitation = invitation!(site, site_admins, site_admin!(site))

      for address <- [expired, revoked, demoted, site_admins] do
        assert {:error, error} = register(address)

        assert refusal(error) == refusal

        assert no_account?(address)
      end

      assert still_there?(expired_invitation)
      assert still_there?(demoted_invitation)
      assert still_there?(site_admins_invitation)
      assert accepted(site, platform_admin) == []
    end

    test "a known account signs in as before; its invitation stays live",
         %{site: site, platform_admin: platform_admin} do
      address = email()
      known = user!(:viewer, %{email: address})
      invitation = invitation!(site, address, platform_admin)

      assert {:ok, signed_in} = register(address)
      assert signed_in.id == known.id
      assert memberships(known) == []
      assert still_there?(invitation)
    end

    test "an unconfirmed account is taken over, not given the invitation, which stays live",
         %{site: site, platform_admin: platform_admin} do
      address = email()
      squatted = user!(:viewer, %{email: address, confirmed_at: nil})
      invitation = invitation!(site, address, platform_admin)

      assert {:ok, user} = register(address)
      assert user.id == squatted.id
      refute is_nil(Accounts.get_user!(user.id, authorize?: false).confirmed_at)
      assert memberships(user) == []
      assert still_there?(invitation)
      assert accepted(site, platform_admin) == []
    end

    test "an account that appears after the gate admitted the address is refused, not invited",
         %{site: site, platform_admin: platform_admin} do
      address = email()
      invitation = invitation!(site, address, platform_admin)

      changeset = register_changeset(address)
      assert changeset.valid?

      # Created between the gate and the write: the upsert matches it, so the
      # row the write returns is not the one it inserted.
      appeared = user!(:viewer, %{email: address})

      assert {:error, error} = Ash.create(changeset)

      assert [{Ash.Error.Changes.InvalidAttribute, :email, "self-registration is disabled" <> _}] =
               refusal(error)

      assert memberships(appeared) == []
      assert still_there?(invitation)
      assert accepted(site, platform_admin) == []
    end
  end

  test "under open registration nothing is honoured: a :viewer, the invitation left live",
       %{site: site, platform_admin: platform_admin} do
    address = email()
    invitation = invitation!(site, address, platform_admin)

    assert {:ok, user} = register(address)
    assert user.role == :viewer
    assert memberships(user) == []
    assert still_there?(invitation)
  end

  test "the address lookup is refused to every actor, a platform admin included",
       %{site: site, platform_admin: platform_admin} do
    address = email()
    invitation!(site, address, platform_admin)

    # A refused read is filtered to nothing, as for `:by_token`.
    assert {:ok, []} = Accounts.list_live_invitations_for_address(address, actor: platform_admin)

    assert {:ok, nil} =
             Accounts.get_live_invitation_for_address(site.id, address,
               actor: site_admin!(site),
               tenant: site.id,
               not_found_error?: false
             )

    # An actor-carrying call is answered with nothing even unauthorized.
    assert {:ok, []} =
             Accounts.list_live_invitations_for_address(address,
               actor: platform_admin,
               authorize?: false
             )

    assert {:ok, [_live]} = Accounts.list_live_invitations_for_address(address, authorize?: false)
  end
end
