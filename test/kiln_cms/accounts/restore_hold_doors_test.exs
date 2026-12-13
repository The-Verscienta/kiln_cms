defmodule KilnCMS.Accounts.RestoreHoldDoorsTest do
  @moduledoc """
  Every door an account held after a restore (`KilnCMS.Accounts.RestoreHold`)
  must find shut, for a held editor and a held admin, with a member who is not
  held walking through the same door as before.

  The last group is the drift check: a new sign-in read, or a new action that
  writes `hashed_password`, fails here until it is classified.

  restore.sh writes the hold (a separate change); here it is written into
  `hashed_password` directly, as the script leaves it.
  """
  # The single-use pending-sign-in record and the reset/magic-link tokens are
  # rows in the shared `tokens` table, and the telemetry handler is global.
  use KilnCMS.DataCase, async: false

  import KilnCMS.PasskeyFixtures, only: [enroll: 2, assertion: 1]
  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import Swoosh.TestAssertions

  alias AshAuthentication.Strategy
  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Changes
  alias KilnCMS.Accounts.Errors.InvitationRefused
  alias KilnCMS.Accounts.PasswordResetMail
  alias KilnCMS.Accounts.PendingSignIn
  alias KilnCMS.Accounts.Preparations
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.SiteSso.Admission
  alias KilnCMS.Accounts.User
  alias KilnCMS.Accounts.User.Senders.SendMagicLink
  alias KilnCMS.Accounts.User.Senders.SendPasswordResetEmail
  alias KilnCMS.Accounts.WebAuthn
  alias KilnCMS.SiteSsoFixtures, as: F
  alias KilnCMS.TwoFactorFixtures
  alias KilnCMSWeb.SecondFactorStepUp
  alias KilnCMSWeb.SocketReauth

  @moduletag :capture_log

  @password "password123456"
  @new_password "a-brand-new-password-789"
  @held_at ~U[2026-12-01 09:30:15Z]

  defp uniq, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "door-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp hold!(user), do: Ash.Seed.update!(user, %{hashed_password: RestoreHold.sentinel(@held_at)})

  defp hash(user), do: Accounts.get_user!(user.id, authorize?: false).hashed_password

  defp password, do: AshAuthentication.Info.strategy!(User, :password)
  defp magic_link, do: AshAuthentication.Info.strategy!(User, :magic_link)
  defp confirmation, do: AshAuthentication.Info.strategy!(User, :confirm_new_user)

  defp sign_in(user, context \\ %{}) do
    Strategy.action(
      password(),
      :sign_in,
      %{"email" => to_string(user.email), "password" => @password},
      context: context
    )
  end

  # Runs `fun` once for a held editor and once for a held admin.
  defp for_each_held(fun), do: Enum.each([:editor, :admin], fun)

  # The token store refuses a held account's session too
  # (`Changes.RefuseRestoreHeldToken`), and a sign-in it refuses fails the
  # same way the door's own refusal does. Its event tells them apart: a door
  # test that sees it has proved only the backstop.
  setup do
    test_pid = self()
    id = "restore-hold-backstop-#{uniq()}"

    :telemetry.attach(
      id,
      [:kiln_cms, :accounts, :restore_hold, :token_refused],
      fn _event, _measurements, meta, _config ->
        send(test_pid, {:token_refused, meta.purpose})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp refused_by_the_door!, do: refute_received({:token_refused, _purpose})

  # Every token AshAuthentication mints is stored (`store_all_tokens?`), so a
  # request that minted nothing added no row. Counted whole: a magic link
  # requested by address is stored under the address, not the account.
  defp token_rows, do: KilnCMS.Repo.aggregate(from(t in "tokens", select: t.jti), :count)

  describe "the password" do
    setup do
      test_pid = self()
      id = "restore-hold-pad-#{uniq()}"

      :telemetry.attach(
        id,
        [:kiln_cms, :accounts, :restore_hold, :timing_pad],
        fn _event, _measurements, _meta, _config -> send(test_pid, :padded) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    test "fails for a held account, padded to a bcrypt round" do
      for_each_held(fn role ->
        held = hold!(user(role))

        assert {:error, %AshAuthentication.Errors.AuthenticationFailed{}} = sign_in(held)
        assert_received :padded
      end)
    end

    test "signs a member in, unpadded" do
      member = user(:editor)

      assert {:ok, %User{id: id}} = sign_in(member)
      assert id == member.id
      refute_received :padded
    end
  end

  describe "the sign-in token exchange" do
    test "a token minted before the hold signs a held account in as nothing" do
      for_each_held(fn role ->
        account = user(role)
        {:ok, %{__metadata__: %{token: token}}} = sign_in(account, %{token_type: :sign_in})
        hold!(account)

        assert {:error, %AshAuthentication.Errors.AuthenticationFailed{}} =
                 Strategy.action(password(), :sign_in_with_token, %{"token" => token}, [])

        refused_by_the_door!()
      end)
    end

    test "a member's exchanges as before" do
      member = user(:editor)
      {:ok, %{__metadata__: %{token: token}}} = sign_in(member, %{token_type: :sign_in})

      assert {:ok, %User{id: id}} =
               Strategy.action(password(), :sign_in_with_token, %{"token" => token}, [])

      assert id == member.id
    end
  end

  describe "the magic link" do
    test "a held account's request mints and mails nothing, and logs no address" do
      for_each_held(fn role ->
        held = hold!(user(role))
        address = to_string(held.email)
        rows = token_rows()

        log =
          capture_log(fn ->
            assert :ok = Strategy.action(magic_link(), :request, %{"email" => address}, [])
          end)

        refute log =~ address
        refute log =~ "held after a restore"
        refused_by_the_door!()
        assert token_rows() == rows
      end)

      KilnCMS.DataCase.drain_oban()
      refute_email_sent()
    end

    test "a member's request mails a link" do
      member = user(:editor)

      assert :ok =
               Strategy.action(magic_link(), :request, %{"email" => to_string(member.email)}, [])

      KilnCMS.DataCase.drain_oban()
      assert_email_sent(fn mail -> assert hd(mail.to) == {"", to_string(member.email)} end)
    end

    # Unreachable through the strategy (its lookup finds no held account); the
    # backstop for any other caller of the sender.
    test "the sender sends a held account nothing" do
      for_each_held(fn role ->
        assert :ok = SendMagicLink.send(hold!(user(role)), "a-token", [])
      end)

      KilnCMS.DataCase.drain_oban()
      refute_email_sent()
    end

    test "a link mailed before the hold signs in as nothing" do
      for_each_held(fn role ->
        account = user(role)
        {:ok, token} = Strategy.MagicLink.request_token_for(magic_link(), account)
        hold!(account)

        assert {:error, _} = Strategy.action(magic_link(), :sign_in, %{"token" => token}, [])
        refused_by_the_door!()
      end)
    end

    test "a member's link signs in" do
      member = user(:editor)
      {:ok, token} = Strategy.MagicLink.request_token_for(magic_link(), member)

      assert {:ok, %User{id: id}} =
               Strategy.action(magic_link(), :sign_in, %{"token" => token}, [])

      assert id == member.id
    end
  end

  describe "the remember-me cookie" do
    defp remember_me_token(account) do
      {:ok, signed_in} =
        Strategy.action(
          password(),
          :sign_in,
          %{"email" => to_string(account.email), "password" => @password, "remember_me" => true},
          []
        )

      signed_in.__metadata__.remember_me.token
    end

    # authorize?: false — the system-only read, as `AshAuthentication.Plug`
    # runs it; the cookie's token is the credential.
    defp remember_me(token),
      do: Accounts.sign_in_with_remember_me(token, authorize?: false, not_found_error?: false)

    test "set before the hold finds no account" do
      for_each_held(fn role ->
        account = user(role)
        token = remember_me_token(account)
        hold!(account)

        # The library's own answer when its subject filter finds no row.
        assert {:error,
                %Ash.Error.Forbidden{
                  errors: [
                    %AshAuthentication.Errors.AuthenticationFailed{
                      caused_by: %{message: "Query returned no users"}
                    }
                  ]
                }} = remember_me(token)

        refused_by_the_door!()
      end)
    end

    test "a member's signs in" do
      member = user(:editor)

      assert {:ok, %User{id: id}} = remember_me(remember_me_token(member))
      assert id == member.id
    end
  end

  describe "a passkey" do
    test "enrolled before the hold, signs in as nothing" do
      for_each_held(fn role ->
        account = user(role)
        credential = "cred-held-#{role}-#{uniq()}"
        {:ok, _passkey} = enroll(account, credential)
        hold!(account)

        assert {:error, :account_unavailable} =
                 WebAuthn.authenticate(WebAuthn.authentication_challenge(), assertion(credential))

        refused_by_the_door!()

        # The read itself finds nothing, rather than failing at the mint.
        # authorize?: false — the system-only read, as the ceremony runs it.
        assert {:ok, nil} =
                 Accounts.complete_passkey_sign_in(account.id,
                   authorize?: false,
                   not_found_error?: false
                 )
      end)
    end

    test "a member's signs in" do
      member = user(:editor)
      credential = "cred-member-#{uniq()}"
      {:ok, _passkey} = enroll(member, credential)

      assert {:ok, %User{id: id}} =
               WebAuthn.authenticate(WebAuthn.authentication_challenge(), assertion(credential))

      assert id == member.id
    end
  end

  describe "a site's single sign-on" do
    setup do
      org = KilnCMS.OrgFixtures.org("hold-sso")
      domain = F.unique_domain()
      F.provider!(org)
      F.domain!(org, domain, verified: true)
      %{org: org, domain: domain}
    end

    defp site_member!(org, address) do
      account = user(:viewer, %{email: address})

      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: account.id,
        organization_id: org.id,
        role: :editor
      })

      account
    end

    defp claims(address), do: %{"email" => address, "email_verified" => true, "sub" => "s-1"}

    test "refuses a held member by name, and its token read finds nothing",
         %{org: org, domain: domain} do
      held = hold!(site_member!(org, "held@#{domain}"))

      assert {:error, :restore_held} = Admission.admit(org.id, claims("held@#{domain}"))

      assert {:ok, nil} =
               Accounts.complete_site_sso_sign_in(held.id,
                 authorize?: false,
                 not_found_error?: false
               )
    end

    test "admits a member", %{org: org, domain: domain} do
      member = site_member!(org, "member@#{domain}")

      assert {:ok, %User{id: id}} = Admission.admit(org.id, claims("member@#{domain}"))
      assert id == member.id
    end
  end

  describe "the operator's single sign-on" do
    defp register_with_sso(address) do
      User
      |> Ash.Changeset.for_create(
        :register_with_sso,
        %{
          user_info: %{"email" => address, "email_verified" => true, "sub" => "sub-#{uniq()}"},
          oauth_tokens: %{"access_token" => "tok"}
        },
        context: %{private: %{ash_authentication?: true}}
      )
      |> Ash.create()
    end

    test "refuses a held account, and leaves its hold in place" do
      for_each_held(fn role ->
        held = hold!(user(role))

        assert {:error, error} = register_with_sso(to_string(held.email))
        assert Exception.message(error) =~ "held after a restore"
        assert RestoreHold.held?(hash(held))
      end)
    end

    test "signs a member in" do
      member = user(:editor)

      assert {:ok, %User{id: id}} = register_with_sso(to_string(member.email))
      assert id == member.id
    end

    # The upsert would otherwise be the one write that could replace the
    # sentinel without passing the guard.
    test "never upserts the password" do
      action = Ash.Resource.Info.action(User, :register_with_sso)

      refute :hashed_password in action.upsert_fields
    end
  end

  describe "password reset" do
    # The request ends as it does for an unknown address, before a token is
    # minted: the token store would refuse a reset token (it has the session
    # purpose), and the library logs that failure with the address.
    test "an anonymous request for a held account mints and mails nothing, and logs no address" do
      for_each_held(fn role ->
        held = hold!(user(role))
        address = to_string(held.email)
        rows = token_rows()

        log =
          capture_log(fn ->
            assert :ok =
                     Strategy.action(password(), :reset_request, %{"email" => address}, [])
          end)

        refute log =~ address
        refute log =~ "held after a restore"
        refused_by_the_door!()
        assert token_rows() == rows
      end)

      KilnCMS.DataCase.drain_oban()
      refute_email_sent()
    end

    test "a member's anonymous request mails a link" do
      member = user(:editor)
      address = to_string(member.email)
      on_exit(fn -> KilnCMS.Accounts.AccountThrottle.reset(address) end)

      assert :ok = Strategy.action(password(), :reset_request, %{"email" => address}, [])

      KilnCMS.DataCase.drain_oban()
      assert_email_sent(fn mail -> assert {_name, ^address} = hd(mail.to) end)
    end

    # Unreachable through the strategy (its lookup finds no held account); the
    # backstop for any other caller of the sender.
    test "the sender sends a held account nothing" do
      for_each_held(fn role ->
        assert :ok = SendPasswordResetEmail.send(hold!(user(role)), "a-token", [])
      end)

      KilnCMS.DataCase.drain_oban()
      refute_email_sent()
    end

    test "the reset mail refuses a held account" do
      for_each_held(fn role ->
        held = hold!(user(role))

        assert {:error, :restore_held} = PasswordResetMail.send(held, nil, :requested)
        assert {:error, :restore_held} = PasswordResetMail.send(held, nil, :breached_sign_in)
      end)
    end

    test "an admin's reset refuses a held account and points at approval" do
      admin = user(:admin)

      for_each_held(fn role ->
        held = hold!(user(role))

        assert {:error, error} = Accounts.send_user_password_reset(held.id, actor: admin)
        assert Exception.message(error) =~ "held after a restore"
      end)

      KilnCMS.DataCase.drain_oban()
      refute_email_sent()
    end

    test "a reset link mailed before the hold does not lift it" do
      for_each_held(fn role ->
        account = user(role)
        {:ok, reset_token} = Strategy.Password.reset_token_for(password(), account)
        held = hold!(account)

        assert {:error, _} =
                 Strategy.action(
                   password(),
                   :reset,
                   %{
                     "reset_token" => reset_token,
                     "password" => @new_password,
                     "password_confirmation" => @new_password
                   },
                   []
                 )

        assert hash(held) == held.hashed_password
      end)
    end

    test "a member's reset link works" do
      member = user(:editor)
      {:ok, reset_token} = Strategy.Password.reset_token_for(password(), member)

      assert {:ok, _} =
               Strategy.action(
                 password(),
                 :reset,
                 %{
                   "reset_token" => reset_token,
                   "password" => @new_password,
                   "password_confirmation" => @new_password
                 },
                 []
               )

      assert Bcrypt.verify_pass(@new_password, hash(member))
    end
  end

  describe "the confirmation link" do
    test "does not confirm a held account" do
      for_each_held(fn role ->
        account = user(role, %{confirmed_at: nil})

        {:ok, token} =
          AshAuthentication.AddOn.Confirmation.confirmation_token(
            confirmation(),
            Ash.Changeset.new(account),
            account
          )

        held = hold!(account)

        assert {:error, _} =
                 Strategy.action(
                   confirmation(),
                   :confirm,
                   %{
                     "confirm" => token,
                     "password" => @password
                   },
                   []
                 )

        after_ = Accounts.get_user!(held.id, authorize?: false)
        assert is_nil(after_.confirmed_at)
        assert after_.hashed_password == held.hashed_password
      end)
    end
  end

  describe "a site invitation" do
    defp invite!(admin, address) do
      invitation =
        Accounts.invite_to_org!(
          %{organization_id: Accounts.default_org_id(), email: address, role: :editor},
          actor: admin
        )

      invitation.__metadata__.token
    end

    test "a held account's one-click accept is refused by name" do
      admin = user(:admin)

      for_each_held(fn role ->
        held = hold!(user(role))
        token = invite!(admin, to_string(held.email))

        assert {:error, error} =
                 Accounts.accept_invitation_for_existing_account(token, authorize?: false)

        assert InvitationRefused.in?(error, :restore_held)
      end)
    end

    test "a member's one-click accept joins" do
      admin = user(:admin)
      member = user(:viewer)
      token = invite!(admin, to_string(member.email))

      assert {:ok, %{outcome: _}} =
               Accounts.accept_invitation_for_existing_account(token, authorize?: false)
    end

    test "accepting over a held, unconfirmed account does not set its password" do
      admin = user(:admin)

      for_each_held(fn role ->
        address = "unconfirmed-#{uniq()}@example.com"
        token = invite!(admin, address)
        held = hold!(user(role, %{email: address, confirmed_at: nil}))

        # authorize?: false — the system-only action, as `InviteLive` runs it.
        assert {:error, _} =
                 Accounts.accept_invitation_with_password(
                   held,
                   %{token: token, password: @new_password, password_confirmation: @new_password},
                   authorize?: false
                 )

        assert hash(held) == held.hashed_password
      end)
    end
  end

  describe "the account's own settings" do
    test "a held account changes no password and enrolls no authenticator" do
      for_each_held(fn role ->
        held = hold!(user(role))

        assert {:error, _} =
                 Accounts.change_password(
                   held,
                   %{
                     current_password: @password,
                     password: @new_password,
                     password_confirmation: @new_password
                   },
                   actor: held
                 )

        assert {:error, error} = Accounts.setup_totp(held, actor: held)
        assert Exception.message(error) =~ "held after a restore"
        assert hash(held) == held.hashed_password
      end)
    end
  end

  describe "the token resource" do
    test "mints no session token for a held account" do
      for_each_held(fn role ->
        held = hold!(user(role))

        refute match?({:ok, _token, _claims}, AshAuthentication.Jwt.token_for_user(held))
        assert_received {:token_refused, "user"}
      end)

      assert {:ok, _token, _claims} = AshAuthentication.Jwt.token_for_user(user(:editor))
    end
  end

  describe "a first factor already passed" do
    @endpoint KilnCMSWeb.Endpoint

    # `mint_and_hold/4` reads the first-factor token out of `__metadata__`.
    defp with_token(user),
      do: %{user | __metadata__: Map.put(user.__metadata__, :token, "stub.jwt.token")}

    test "a pending second-factor step resolves to nothing once the account is held" do
      for_each_held(fn role ->
        {account, _secret} = TwoFactorFixtures.enabled_user(role: role)
        blob = PendingSignIn.mint_and_hold(:session, @endpoint, with_token(account))
        hold!(account)

        assert :error = PendingSignIn.resolve(:session, @endpoint, blob, :any)
      end)

      {member, _secret} = TwoFactorFixtures.enabled_user(role: :editor)
      blob = PendingSignIn.mint_and_hold(:session, @endpoint, with_token(member))
      assert {:ok, _} = PendingSignIn.resolve(:session, @endpoint, blob, :any)
    end

    test "the step-up decision refuses a held account at either door" do
      conn = Plug.Test.conn(:get, "/")

      for_each_held(fn role ->
        held = hold!(user(role))

        assert {:refuse, :restore_held} = SecondFactorStepUp.decide(conn, held)
        assert {:refuse, :restore_held} = SecondFactorStepUp.decide(conn, held, surface: :api)
      end)

      assert :none = SecondFactorStepUp.decide(conn, user(:editor))
    end

    test "an open socket's actor reloads as nothing once the account is held" do
      for_each_held(fn role ->
        account = user(role)
        hold!(account)

        assert :error = SocketReauth.reload_actor(account)
      end)

      member = user(:editor)
      assert {:ok, %User{id: id}} = SocketReauth.reload_actor(member)
      assert id == member.id
    end
  end

  describe "drift" do
    # The reads that end in a session token, and the preparation that mints it.
    @minting [
      AshAuthentication.Strategy.Password.SignInPreparation,
      AshAuthentication.Strategy.Password.SignInWithTokenPreparation,
      AshAuthentication.Strategy.MagicLink.SignInPreparation,
      AshAuthentication.Strategy.RememberMe.SignInPreparation,
      AshAuthentication.Strategy.ApiKey.SignInPreparation,
      KilnCMS.Accounts.Preparations.PasskeySessionToken
    ]

    # The changes that write `hashed_password`.
    @writes_password [
      AshAuthentication.Strategy.Password.HashPasswordChange,
      Changes.ClaimUnconfirmedAccount,
      Changes.ApproveRestoreHold,
      Changes.AnonymizeUser,
      Changes.RegisterWithSso,
      Changes.RegisterWithSiteSso
    ]

    # Updates that write it and are allowed to on a held account: the approval
    # lifts the hold, and erasure replaces it with nothing at all.
    @lifts_or_erases [:approve_restore_hold, :anonymize]

    # Updates that neither write a password nor open a second factor, so a
    # held account changing them signs nobody in.
    @harmless [
      :update_profile,
      :set_nav_preset,
      :set_status_marks,
      :set_content_list_columns,
      :update_notification_prefs,
      :manage_access,
      :grant_temporary_role,
      :revoke_temporary_role,
      :expire_role_grant,
      :sync_billing_audiences,
      :regenerate_totp_recovery_codes,
      :consume_totp_recovery_code,
      :disable_totp,
      # An admin's reset of someone's factors (#2536): clears them, writes no
      # password, and the held account still signs in with none.
      :reset_second_factor,
      # The same reset done on the server (#3844): the same columns.
      :reset_second_factor_from_server
    ]

    defp modules(entries, key) do
      Enum.flat_map(entries, fn entry ->
        case Map.get(entry, key) do
          {module, _opts} -> [module]
          _other -> []
        end
      end)
    end

    defp guarded do
      User
      |> Ash.Resource.Info.changes()
      |> Enum.find_value(fn
        %{change: {Changes.RefuseRestoreHeld, _}, where: where} ->
          Enum.find_value(where, fn
            {Ash.Resource.Validation.ActionIs, opts} -> List.wrap(opts[:action])
            _other -> nil
          end)

        _other ->
          nil
      end)
    end

    test "every read that mints a session refuses a held account" do
      for action <- Ash.Resource.Info.actions(User), action.type == :read do
        preparations = modules(action.preparations, :preparation)

        if Enum.any?(preparations, &(&1 in @minting)) do
          assert Preparations.RefuseRestoreHeld in preparations,
                 "#{action.name} mints a session token without RefuseRestoreHeld"
        end
      end
    end

    test "the password read pads rather than filters, above the strategy's preparation" do
      action = Ash.Resource.Info.action(User, :sign_in_with_password)
      preparations = Enum.map(action.preparations, & &1.preparation)

      refusal = Enum.find_index(preparations, &match?({Preparations.RefuseRestoreHeld, _}, &1))

      strategy =
        Enum.find_index(
          preparations,
          &match?({AshAuthentication.Strategy.Password.SignInPreparation, _}, &1)
        )

      assert {_, opts} = Enum.at(preparations, refusal)
      assert opts[:pad_timing?]
      assert refusal < strategy
    end

    test "every update that writes a password is guarded, or lifts or erases the hold" do
      guarded = guarded()

      for action <- Ash.Resource.Info.actions(User),
          action.type == :update,
          Enum.any?(modules(action.changes, :change), &(&1 in @writes_password)) do
        assert action.name in guarded or action.name in @lifts_or_erases,
               "#{action.name} writes hashed_password on a held account unguarded"
      end
    end

    test "both anonymous credential-mail requests look the address up through the held filter" do
      reset = Ash.Resource.Info.action(User, :request_password_reset_token)
      assert {_module, opts} = reset.run
      assert opts[:action] == :get_unheld_by_email

      assert magic_link().lookup_action_name == :get_unheld_by_email

      lookup = Ash.Resource.Info.action(User, :get_unheld_by_email)
      assert Preparations.RefuseRestoreHeld in modules(lookup.preparations, :preparation)
    end

    test "every update is classified" do
      classified = guarded() ++ @lifts_or_erases ++ @harmless

      for action <- Ash.Resource.Info.actions(User), action.type == :update do
        assert action.name in classified,
               "#{action.name} is new: add it to RefuseRestoreHeld's list in User, " <>
                 "or to @harmless here if it neither writes a password nor opens a factor"
      end
    end

    test "creates that write a password make new rows, except the SSO upsert" do
      for action <- Ash.Resource.Info.actions(User),
          action.type == :create,
          Enum.any?(modules(action.changes, :change), &(&1 in @writes_password)) do
        if action.upsert? do
          assert action.name == :register_with_sso
          refute :hashed_password in action.upsert_fields
        end
      end
    end
  end
end
