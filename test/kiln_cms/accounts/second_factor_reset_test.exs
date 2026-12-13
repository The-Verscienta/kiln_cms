defmodule KilnCMS.Accounts.SecondFactorResetTest do
  @moduledoc """
  `User.:reset_second_factor` (#2536): a standing platform admin resets the
  two-step sign-in of a member who lost every factor. What it removes, who may
  run it and on whom, the admin's own step-up, the events in the site's and
  the instance log, the site alert, and the one mail to the person.

  `async: false`: alerts are turned on (`KilnCMS.Test.SecurityAlerts.enable/0`,
  an `Application.put_env`).
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  @moduletag :capture_log
  # Some tests make a second site; the console-origin refusal (ADR 0093) would
  # then refuse every platform-admin write, which is not what they test.
  @moduletag :console_host_declared

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.NothingToReset
  alias KilnCMS.Accounts.Errors.PlatformAdminTarget
  alias KilnCMS.Accounts.Passkey
  alias KilnCMS.Accounts.User
  alias KilnCMS.Mail
  alias KilnCMS.Mail.DeliveryWorker
  alias KilnCMS.Security
  alias KilnCMS.Security.Recorder
  alias KilnCMS.Test.SecurityAlerts
  alias KilnCMS.TwoFactorFixtures

  @subject "Two-step sign-in was reset on your"

  setup do
    SecurityAlerts.enable()
    :ok
  end

  # --- fixtures --------------------------------------------------------------

  defp user!(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "reset-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  # A standing platform admin with an authenticator app of their own.
  defp admin! do
    {admin, _secret} = TwoFactorFixtures.enabled_user(role: :admin)
    admin
  end

  # A member with an authenticator app, recovery codes and two passkeys.
  defp locked_out_member! do
    {person, _secret} = TwoFactorFixtures.enabled_user(role: :editor)
    {person, _codes} = TwoFactorFixtures.with_recovery_codes(person)
    passkey!(person)
    passkey!(person)
    person
  end

  # A platform admin (or not, by `attrs`) with an authenticator app,
  # recovery codes and two passkeys.
  defp locked_out_platform_admin!(attrs) do
    {person, _secret} = TwoFactorFixtures.enabled_user(attrs)
    {person, _codes} = TwoFactorFixtures.with_recovery_codes(person)
    passkey!(person)
    passkey!(person)
    person
  end

  defp platform_admin_target?(error) do
    Enum.any?(Ash.Error.to_error_class(error).errors, &match?(%PlatformAdminTarget{}, &1))
  end

  defp passkey!(user) do
    Ash.Seed.seed!(Passkey, %{
      user_id: user.id,
      name: "Laptop",
      credential_id: "reset-#{System.unique_integer([:positive])}",
      public_key: :erlang.term_to_binary(%{stub: :cose_key}),
      sign_count: 0
    })
  end

  defp ctx(org_id) do
    %{
      Recorder.tenant_key() => org_id,
      Recorder.context_key() => %{ip: "203.0.113.9", user_agent: nil}
    }
  end

  defp reset(person, admin, opts \\ []) do
    org_id = Keyword.get(opts, :org_id, Accounts.default_org_id())
    params = Keyword.get(opts, :params, %{})

    context =
      if Keyword.get(opts, :verified?, true),
        do: TwoFactorFixtures.verified_now(ctx(org_id)),
        else: ctx(org_id)

    Accounts.reset_second_factor(person, params, actor: admin, context: context)
  end

  defp row(user), do: Accounts.get_user!(user.id, authorize?: false)

  defp passkeys(user), do: Accounts.list_passkeys!(user.id, authorize?: false)

  defp events(org_id \\ Accounts.default_org_id()) do
    [authorize?: false, tenant: org_id, page: [limit: 200]]
    |> Security.list_events!()
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :second_factor_reset))
  end

  defp instance_events do
    [authorize?: false, page: [limit: 200]]
    |> Security.list_instance_events!()
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :second_factor_reset))
  end

  defp mails_to(user) do
    address = to_string(user.email)

    for %{args: %{"to" => [_name, ^address]} = args} <- all_enqueued(worker: DeliveryWorker),
        {:ok, mail} = Mail.open_args(args),
        String.starts_with?(mail.subject, @subject),
        do: mail
  end

  defp alert_kinds(org_id) do
    for %{"kind" => kind, "org_id" => ^org_id} <- SecurityAlerts.dispatches(), do: kind
  end

  defp jwt(user) do
    {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)
    {:ok, %{"jti" => jti}} = AshAuthentication.Jwt.peek(token)
    jti
  end

  defp revoked?(jti),
    do: AshAuthentication.TokenResource.Actions.jti_revoked?(KilnCMS.Accounts.Token, jti)

  defp untouched?(person) do
    stored = row(person)

    not is_nil(stored.totp_confirmed_at) and stored.totp_recovery_hashes != [] and
      length(passkeys(person)) == 2
  end

  # --- the reset -------------------------------------------------------------

  describe "a standing platform admin" do
    test "removes the authenticator app, recovery codes and every passkey" do
      admin = admin!()
      person = locked_out_member!()

      assert {:ok, %User{}} = reset(person, admin)

      stored = row(person)
      assert is_nil(stored.totp_confirmed_at)
      assert is_nil(stored.totp_secret)
      assert is_nil(stored.totp_pending_secret)
      assert stored.totp_recovery_hashes == []
      assert passkeys(person) == []
      refute Accounts.has_second_factor?(stored)
    end

    test "clears from the locked row, not the struct the console loaded" do
      admin = admin!()
      # Loaded before the person enrolled anything.
      stale = user!(:editor)

      {_, _} =
        TwoFactorFixtures.with_recovery_codes(
          Ash.Seed.update!(stale, %{
            totp_secret: :crypto.strong_rand_bytes(20),
            totp_confirmed_at: DateTime.utc_now()
          })
        )

      assert {:ok, _} = reset(stale, admin)
      assert is_nil(row(stale).totp_confirmed_at)
      assert row(stale).totp_recovery_hashes == []
    end

    test "ends every session the person holds" do
      admin = admin!()
      person = locked_out_member!()
      jti = jwt(person)
      refute revoked?(jti)

      assert {:ok, _} = reset(person, admin)
      assert revoked?(jti)
    end

    test "leaves API keys and the person's other data alone" do
      admin = admin!()
      person = locked_out_member!()

      {:ok, key} =
        Accounts.mint_api_key(person.id, "ci", DateTime.add(DateTime.utc_now(), 86_400), %{},
          actor: admin
        )

      assert {:ok, _} = reset(person, admin)

      [stored_key] = Accounts.list_api_keys!(person.id, authorize?: false)
      assert stored_key.id == key.id
      assert is_nil(stored_key.revoked_at)
      assert row(person).role == :editor
    end

    test "resets someone whose temporary platform admin grant has expired (#3844)" do
      admin = admin!()

      person =
        locked_out_platform_admin!(
          role: :editor,
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
        )

      assert {:ok, _} = reset(person, admin)
      assert passkeys(person) == []
    end

    test "resets a passkey-only account" do
      admin = admin!()
      person = user!(:editor)
      passkey!(person)

      assert {:ok, _} = reset(person, admin)
      assert passkeys(person) == []
      assert [%{metadata: %{"passkeys" => 1, "totp" => 0, "recovery_codes" => 0}}] = events()
    end
  end

  describe "the record" do
    test "one event in the site's log and one in the instance log, naming both" do
      admin = admin!()
      person = locked_out_member!()

      assert {:ok, _} = reset(person, admin)

      assert [event] = events()
      assert event.actor_id == admin.id
      assert event.target_type == "user"
      assert event.target_id == person.id
      assert event.metadata == %{"totp" => 1, "recovery_codes" => 10, "passkeys" => 2}
      assert event.ip == "203.0.113.9"

      assert [instance] = instance_events()
      assert instance.actor_id == admin.id
      assert instance.target_id == person.id
      assert instance.metadata == event.metadata
    end

    test "no per-factor events" do
      admin = admin!()
      person = locked_out_member!()
      assert {:ok, _} = reset(person, admin)

      types =
        [authorize?: false, tenant: Accounts.default_org_id(), page: [limit: 200]]
        |> Security.list_events!()
        |> then(fn
          %{results: results} -> results
          list -> list
        end)
        |> Enum.filter(&(&1.target_id == person.id))
        |> Enum.map(& &1.type)

      refute :passkey_removed in types
      refute :second_factor_removed in types
    end

    test "raises the site's two_factor_disabled alert" do
      admin = admin!()
      person = locked_out_member!()

      assert {:ok, _} = reset(person, admin)
      assert "two_factor_disabled" in alert_kinds(Accounts.default_org_id())
    end

    test "mails the person once, naming the administrator and the next sign-in" do
      admin = admin!() |> Ash.Seed.update!(%{name: "Ops Olu"})
      person = locked_out_member!()

      assert {:ok, _} = reset(person, admin)

      assert [mail] = mails_to(person)
      assert mail.html_body =~ "Ops Olu"
      assert mail.html_body =~ "every passkey were removed"
      assert mail.html_body =~ "When you next sign in"
      assert mail.html_body =~ "reset your password"
      refute mail.html_body =~ to_string(admin.email)
      # No mail per passkey or for the app on its own.
      refute Enum.any?(
               all_enqueued(worker: DeliveryWorker),
               fn %{args: args} ->
                 {:ok, other} = Mail.open_args(args)
                 String.starts_with?(other.subject, "A second factor was removed")
               end
             )
    end
  end

  # --- refusals --------------------------------------------------------------

  describe "refuses" do
    test "an editor, a viewer and no actor" do
      person = locked_out_member!()

      for actor <- [user!(:editor), user!(:viewer)] do
        assert {:error, %Ash.Error.Forbidden{}} = reset(person, actor)
      end

      assert {:error, _} = reset(person, nil)
      assert untouched?(person)
      assert events() == []
    end

    test "a site's admin, who is no platform admin" do
      site_admin = user!(:viewer)

      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: site_admin.id,
        organization_id: Accounts.default_org_id(),
        role: :admin
      })

      site_admin = Ash.Seed.update!(site_admin, %{totp_confirmed_at: DateTime.utc_now()})
      person = locked_out_member!()

      assert {:error, %Ash.Error.Forbidden{}} = reset(person, site_admin)
      assert untouched?(person)
    end

    test "a temporary platform admin" do
      {temp, _secret} =
        TwoFactorFixtures.enabled_user(
          role: :editor,
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      person = locked_out_member!()

      assert {:error, error} = reset(person, temp)
      assert Exception.message(error) =~ "standing admin"
      # Its own message (#3844), not the tier-granting one.
      assert Exception.message(error) =~ "reset someone's two-step sign-in"
      refute Exception.message(error) =~ "can only be granted"
      assert untouched?(person)
      assert events() == []
    end

    # Not a power-reducing write (`ConsoleOrigin.power_reducing/0`): it opens
    # the account to whoever next proves its password.
    @tag console_host_declared: false
    test "every platform admin while the console shares an origin (ADR 0093)" do
      admin = admin!()
      person = locked_out_member!()
      KilnCMS.OrgFixtures.org("reset-shared")

      assert {:error, %Ash.Error.Forbidden{}} = reset(person, admin)
      assert untouched?(person)
      assert events() == []
    end

    # #3844: another platform admin's account is reset on the server.
    test "a standing platform admin's account, naming the server command" do
      admin = admin!()
      target = locked_out_platform_admin!(role: :admin)

      assert {:error, error} = reset(target, admin)
      assert platform_admin_target?(error)
      assert Exception.message(error) =~ "KilnCMS.Release.reset_second_factor"
      assert untouched?(target)
      assert events() == []
      assert instance_events() == []
      assert mails_to(target) == []
    end

    test "an account with a live temporary platform admin grant" do
      admin = admin!()

      target =
        locked_out_platform_admin!(
          role: :editor,
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      assert {:error, error} = reset(target, admin)
      assert platform_admin_target?(error)
      assert untouched?(target)
      assert events() == []
    end

    test "a standing platform admin holding a lower temporary grant" do
      admin = admin!()

      target =
        locked_out_platform_admin!(
          role: :admin,
          granted_role: :editor,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      assert {:error, error} = reset(target, admin)
      assert platform_admin_target?(error)
      assert untouched?(target)
    end

    test "a platform admin granted the role after the console loaded the account" do
      admin = admin!()
      target = locked_out_platform_admin!(role: :editor)
      # The struct the console holds still says editor; the row does not.
      Ash.Seed.update!(target, %{role: :admin})

      assert {:error, error} = reset(target, admin)
      assert platform_admin_target?(error)
      assert untouched?(target)
    end

    test "a platform admin who is not a member of the console's site: the platform-admin reason" do
      admin = admin!()
      site = KilnCMS.OrgFixtures.org("reset-pa-other")
      target = locked_out_platform_admin!(role: :admin)

      assert {:error, error} = reset(target, admin, org_id: site.id)
      assert platform_admin_target?(error)
      assert untouched?(target)
    end

    test "the admin's own account, pointing to Settings" do
      admin = admin!()
      {admin, _codes} = TwoFactorFixtures.with_recovery_codes(admin)

      assert {:error, %Ash.Error.Invalid{} = error} = reset(admin, admin)
      assert Exception.message(error) =~ "Settings"
      refute is_nil(row(admin).totp_confirmed_at)
    end

    test "an erased account" do
      admin = admin!()
      person = locked_out_member!() |> Ash.Seed.update!(%{anonymized_at: DateTime.utc_now()})

      assert {:error, error} = reset(person, admin)
      assert Exception.message(error) =~ "erased"
      assert length(passkeys(person)) == 2
    end

    test "an account that is not a member of the console's site" do
      admin = admin!()
      site = KilnCMS.OrgFixtures.org("reset-other")
      person = locked_out_member!()

      assert {:error, error} = reset(person, admin, org_id: site.id)
      assert Exception.message(error) =~ "isn't a member of this site"
      assert untouched?(person)
      assert events(site.id) == []
    end

    test "an account with nothing to reset: no event, no mail, sessions kept" do
      admin = admin!()
      person = user!(:editor)
      jti = jwt(person)

      assert {:error, error} = reset(person, admin)

      assert Enum.any?(
               Ash.Error.to_error_class(error).errors,
               &match?(%NothingToReset{}, &1)
             )

      refute revoked?(jti)
      assert events() == []
      assert mails_to(person) == []
    end
  end

  describe "the admin's own second factor" do
    test "is required when the session's mark is not fresh" do
      admin = admin!()
      person = locked_out_member!()

      assert {:error, error} = reset(person, admin, verified?: false)
      assert Exception.message(error) =~ "Confirm with a code"
      assert untouched?(person)
    end

    test "a current code from the admin's app does instead" do
      {admin, secret} = TwoFactorFixtures.enabled_user(role: :admin)
      person = locked_out_member!()

      assert {:ok, _} =
               reset(person, admin,
                 verified?: false,
                 params: %{code: TwoFactorFixtures.current_code(secret)}
               )

      assert passkeys(person) == []
    end

    test "a wrong code is refused" do
      admin = admin!()
      person = locked_out_member!()

      assert {:error, error} = reset(person, admin, verified?: false, params: %{code: "000000"})
      assert Exception.message(error) =~ "isn't valid"
      assert untouched?(person)
    end

    test "an admin with no second factor of their own is refused" do
      admin = user!(:admin)
      person = locked_out_member!()

      assert {:error, error} = reset(person, admin)
      assert Exception.message(error) =~ "Set up two-step sign-in on your own account first"
      assert untouched?(person)
    end
  end

  describe "the passkey action it uses" do
    test "is refused to every person, a platform admin included" do
      admin = admin!()
      person = user!(:editor)
      passkey = passkey!(person)

      for actor <- [admin, person] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.forget_passkey_on_second_factor_reset(passkey, actor: actor)
      end

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.forget_passkey_on_second_factor_reset(passkey,
                 actor: KilnCMS.SystemActor.new(:account_takeover)
               )

      assert length(passkeys(person)) == 1
    end
  end
end
