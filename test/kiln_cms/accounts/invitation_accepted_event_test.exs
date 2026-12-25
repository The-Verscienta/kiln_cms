defmodule KilnCMS.Accounts.InvitationAcceptedEventTest do
  @moduledoc """
  Every accepted invitation is on the record (#2575): `Invitations.honour/4`
  records one `invitation_accepted` in the invited site's log, on each accept
  path, whatever the accept changed — `joined`, `raised`, or `already_member`
  when it changed nothing. A refused accept and a rolled-back one record none.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.InvitationRefused
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMS.Repo
  alias KilnCMS.Security

  @moduletag :capture_log
  @moduletag :console_host_declared

  @password "invitee-password-123"

  defp uniq, do: System.unique_integer([:positive])
  defp address, do: "iae-#{uniq()}@example.com"

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: address(),
          hashed_password: Bcrypt.hash_pwd_salt("squatter-password-456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp invite!(admin, site, attrs \\ %{}) do
    invitation =
      Accounts.invite_to_org!(
        Map.merge(%{organization_id: site.id, email: address(), role: :editor}, attrs),
        actor: admin
      )

    {invitation, invitation.__metadata__.token}
  end

  defp member!(user, org_id, role) do
    Ash.Seed.seed!(OrgMembership, %{organization_id: org_id, user_id: user.id, role: role})
  end

  defp events(org_id, type) do
    Security.list_events!(actor: user(:admin), tenant: org_id, page: [limit: 200])
    |> Map.get(:results)
    |> Enum.filter(&(&1.type == type))
  end

  defp accepted(org_id), do: events(org_id, :invitation_accepted)

  defp accept_existing(token),
    do: Accounts.accept_invitation_for_existing_account(token, authorize?: false)

  defp custom_role!(admin, site),
    do:
      Accounts.create_role!(
        %{name: "Desk #{System.unique_integer([:positive])}", org_id: site.id},
        actor: admin
      )

  defp password_attrs(token),
    do: %{token: token, password: @password, password_confirmation: @password}

  setup do
    %{site: org("accepted"), admin: user(:admin)}
  end

  describe "the one-click accept (a confirmed account)" do
    test "a join records invitation_accepted beside role_granted", %{site: site, admin: admin} do
      {invitation, token} = invite!(admin, site)
      owner = user(:viewer, %{email: to_string(invitation.email)})

      assert {:ok, %{outcome: :joined, role: :editor}} = accept_existing(token)

      assert [event] = accepted(site.id)
      assert event.metadata == %{"outcome" => "joined", "role" => "editor", "via" => "link"}
      assert event.actor_id == owner.id
      assert event.target_type == "invitation"
      assert event.target_id == invitation.id

      # In addition to the membership's own event, not instead of it.
      assert Enum.any?(events(site.id, :role_granted), &(&1.target_id == owner.id))
    end

    test "a raise records the tier now held", %{site: site, admin: admin} do
      {invitation, token} = invite!(admin, site, %{role: :admin})
      owner = user(:viewer, %{email: to_string(invitation.email)})
      member!(owner, site.id, :viewer)

      assert {:ok, %{outcome: :raised, role: :admin}} = accept_existing(token)

      assert [%{metadata: %{"outcome" => "raised", "role" => "admin", "via" => "link"}}] =
               accepted(site.id)
    end

    test "an accept that changed nothing is still recorded, with the higher tier held",
         %{site: site, admin: admin} do
      {invitation, token} = invite!(admin, site, %{role: :viewer})
      owner = user(:viewer, %{email: to_string(invitation.email)})
      member!(owner, site.id, :editor)

      assert {:ok, %{outcome: :already_member, role: :editor}} = accept_existing(token)

      assert [event] = accepted(site.id)

      assert event.metadata == %{
               "outcome" => "already_member",
               "role" => "editor",
               "via" => "link"
             }

      assert event.actor_id == owner.id
      # The only record of it: no role changed.
      refute Enum.any?(events(site.id, :role_granted), &(&1.target_id == owner.id))
    end

    test "a custom role that was not applied is on the record, and the member is untouched (#3180)",
         %{site: site, admin: admin} do
      role = custom_role!(admin, site)

      # A lower tier, and the tier already held.
      for {invited, held} <- [{:viewer, :editor}, {:editor, :editor}] do
        {invitation, token} = invite!(admin, site, %{role: invited, role_id: role.id})
        owner = user(:viewer, %{email: to_string(invitation.email)})
        row = member!(owner, site.id, held)

        assert {:ok, %{outcome: :already_member, role: ^held, custom_role_dropped?: true}} =
                 accept_existing(token)

        assert [event] = Enum.filter(accepted(site.id), &(&1.actor_id == owner.id))

        # That one was dropped, never which: the name is the site's own label.
        assert event.metadata == %{
                 "outcome" => "already_member",
                 "role" => Atom.to_string(held),
                 "via" => "link",
                 "custom_role" => "not_applied"
               }

        after_row = Accounts.get_org_membership!(owner.id, site.id, authorize?: false)
        assert after_row.role_id == nil
        assert after_row.updated_at == row.updated_at
      end
    end

    test "one dropped for a member below the invited tier is reported too (#3180)",
         %{site: site, admin: admin} do
      # A sender who is no longer a platform admin raises nobody (#2451).
      sender = user(:admin)
      role = custom_role!(admin, site)
      {invitation, token} = invite!(sender, site, %{role: :editor, role_id: role.id})
      owner = user(:viewer, %{email: to_string(invitation.email)})
      member!(owner, site.id, :viewer)
      Ash.Seed.update!(sender, %{role: :viewer})

      assert {:ok, %{outcome: :already_member, role: :viewer, custom_role_dropped?: true}} =
               accept_existing(token)

      assert [%{metadata: %{"role" => "viewer", "custom_role" => "not_applied"}}] =
               accepted(site.id)

      assert Accounts.get_org_membership!(owner.id, site.id, authorize?: false).role_id == nil
    end

    test "a custom role the member already holds is not reported as dropped (#3180)",
         %{site: site, admin: admin} do
      role = custom_role!(admin, site)
      {invitation, token} = invite!(admin, site, %{role: :editor, role_id: role.id})
      owner = user(:viewer, %{email: to_string(invitation.email)})
      owner |> member!(site.id, :editor) |> Ash.Seed.update!(%{role_id: role.id})

      assert {:ok, %{outcome: :already_member, custom_role_dropped?: false}} =
               accept_existing(token)

      assert [%{metadata: metadata}] = accepted(site.id)
      refute Map.has_key?(metadata, "custom_role")
    end

    test "a different custom role than the member's is, and theirs stays (#3180)",
         %{site: site, admin: admin} do
      held = custom_role!(admin, site)
      invited = custom_role!(admin, site)
      {invitation, token} = invite!(admin, site, %{role: :editor, role_id: invited.id})
      owner = user(:viewer, %{email: to_string(invitation.email)})
      owner |> member!(site.id, :editor) |> Ash.Seed.update!(%{role_id: held.id})

      assert {:ok, %{outcome: :already_member, custom_role_dropped?: true}} =
               accept_existing(token)

      assert [%{metadata: %{"custom_role" => "not_applied"}}] = accepted(site.id)

      assert Accounts.get_org_membership!(owner.id, site.id, authorize?: false).role_id ==
               held.id
    end

    test "a custom role that was applied, by a join or a raise, is not reported (#3180)",
         %{site: site, admin: admin} do
      role = custom_role!(admin, site)

      for {held, outcome} <- [{nil, :joined}, {:viewer, :raised}] do
        {invitation, token} = invite!(admin, site, %{role: :editor, role_id: role.id})
        owner = user(:viewer, %{email: to_string(invitation.email)})
        if held, do: member!(owner, site.id, held)

        assert {:ok, %{outcome: ^outcome, custom_role_dropped?: false}} = accept_existing(token)

        assert Accounts.get_org_membership!(owner.id, site.id, authorize?: false).role_id ==
                 role.id

        # And the membership's own event (#4042). Nobody gave it but the link.
        assert [event] =
                 Enum.filter(
                   events(site.id, :member_custom_role_changed),
                   &(&1.target_id == owner.id)
                 )

        assert event.metadata == %{"change" => "assigned", "role_id" => role.id}
        assert event.actor_id == nil
      end

      refute Enum.any?(accepted(site.id), &Map.has_key?(&1.metadata, "custom_role"))
    end

    test "a made-up, expired, revoked or used link, or a withdrawn admin invitation, records nothing more",
         %{site: site, admin: admin} do
      {used_invitation, used} = invite!(admin, site)
      user(:viewer, %{email: to_string(used_invitation.email)})
      {:ok, %{outcome: :joined}} = accept_existing(used)
      assert [_one] = accepted(site.id)

      {expired_invitation, expired} = invite!(admin, site)

      Ash.Seed.update!(expired_invitation, %{
        expires_at: DateTime.add(DateTime.utc_now(), -1, :minute)
      })

      user(:viewer, %{email: to_string(expired_invitation.email)})

      {revoked_invitation, revoked} = invite!(admin, site)
      :ok = Accounts.revoke_invitation(revoked_invitation, actor: admin)
      user(:viewer, %{email: to_string(revoked_invitation.email)})

      sender = user(:admin)
      {withdrawn_invitation, withdrawn} = invite!(sender, site, %{role: :admin})
      user(:viewer, %{email: to_string(withdrawn_invitation.email)})
      Ash.Seed.update!(sender, %{role: :viewer})

      for token <- [Invitations.generate_token(), used, expired, revoked, withdrawn] do
        assert {:error, error} = accept_existing(token)
        assert InvitationRefused.in?(error, :invalid)
      end

      assert [_still_one] = accepted(site.id)
    end
  end

  describe "the password accepts" do
    test "a new account records a join", %{site: site, admin: admin} do
      {_invitation, token} = invite!(admin, site, %{role: :editor})

      assert {:ok, user} =
               Accounts.register_with_invitation(password_attrs(token), authorize?: false)

      assert [event] = accepted(site.id)
      assert event.metadata == %{"outcome" => "joined", "role" => "editor", "via" => "link"}
      assert event.actor_id == user.id
    end

    test "an unconfirmed account below the invited tier records a raise",
         %{site: site, admin: admin} do
      {invitation, token} = invite!(admin, site, %{role: :editor})
      squatter = user(:viewer, %{email: to_string(invitation.email), confirmed_at: nil})
      member!(squatter, site.id, :viewer)

      assert {:ok, _user} =
               Accounts.accept_invitation_with_password(squatter, password_attrs(token),
                 authorize?: false
               )

      assert [%{metadata: %{"outcome" => "raised", "role" => "editor"}} = event] =
               accepted(site.id)

      assert event.actor_id == squatter.id
    end

    test "an unconfirmed account already at the tier records already_member",
         %{site: site, admin: admin} do
      {invitation, token} = invite!(admin, site, %{role: :viewer})
      squatter = user(:viewer, %{email: to_string(invitation.email), confirmed_at: nil})
      member!(squatter, site.id, :editor)

      assert {:ok, _user} =
               Accounts.accept_invitation_with_password(squatter, password_attrs(token),
                 authorize?: false
               )

      assert [%{metadata: %{"outcome" => "already_member", "role" => "editor"}}] =
               accepted(site.id)
    end

    test "a refused accept records nothing", %{site: site, admin: admin} do
      {invitation, token} = invite!(admin, site)
      Ash.Seed.update!(invitation, %{expires_at: DateTime.add(DateTime.utc_now(), -1, :minute)})

      assert {:error, _error} =
               Accounts.register_with_invitation(password_attrs(token), authorize?: false)

      # A mismatched confirmation fails the whole action.
      {_live, live_token} = invite!(admin, site)

      assert {:error, _error} =
               Accounts.register_with_invitation(
                 %{password_attrs(live_token) | password_confirmation: "something-else-789"},
                 authorize?: false
               )

      assert accepted(site.id) == []
    end
  end

  describe "honour/4" do
    test "rolled back by its caller, it records nothing and leaves the invitation",
         %{site: site, admin: admin} do
      {invitation, token} = invite!(admin, site)
      owner = user(:viewer, %{email: to_string(invitation.email)})

      assert {:error, :rolled_back} =
               Repo.transaction(fn ->
                 assert {:ok, %{outcome: :joined}} =
                          Invitations.honour(owner, invitation, %{}, via: :link)

                 assert [_recorded_inside] = accepted(site.id)
                 Repo.rollback(:rolled_back)
               end)

      assert accepted(site.id) == []
      assert Invitations.peek(token).id == invitation.id

      assert {:ok, nil} =
               Accounts.get_org_membership(owner.id, site.id,
                 authorize?: false,
                 not_found_error?: false
               )
    end

    test "records the via it is given, for the SSO paths to come", %{site: site, admin: admin} do
      {invitation, _token} = invite!(admin, site)
      owner = user(:viewer, %{email: to_string(invitation.email)})

      assert {:ok, %{outcome: :joined, role: :editor}} =
               Invitations.honour(owner, invitation, %{}, via: :sso, carry_legacy?: false)

      assert [%{metadata: %{"via" => "sso"}}] = accepted(site.id)
    end

    test "an unknown via is refused before anything is written", %{site: site, admin: admin} do
      {invitation, token} = invite!(admin, site)
      owner = user(:viewer, %{email: to_string(invitation.email)})

      assert_raise ArgumentError, fn ->
        Invitations.honour(owner, invitation, %{}, via: :carrier_pigeon)
      end

      assert Invitations.peek(token)
      assert accepted(site.id) == []
    end
  end

  test "another site's admin cannot read the event", %{site: site, admin: admin} do
    {invitation, token} = invite!(admin, site)
    user(:viewer, %{email: to_string(invitation.email)})
    {:ok, %{outcome: :joined}} = accept_existing(token)
    assert [_event] = accepted(site.id)

    elsewhere = org("accepted-elsewhere")
    outsider = user(:viewer)
    member!(outsider, elsewhere.id, :admin)

    assert {:ok, []} = Security.list_events(actor: outsider, tenant: site.id)
  end
end
