defmodule KilnCMS.Accounts.RestoreHoldApprovalTest do
  @moduledoc """
  `User.:approve_restore_hold`: a standing platform admin lets an account held
  after a restore (`KilnCMS.Accounts.RestoreHold`) back in, and the account is
  mailed a link to set a new password.

  Not `async: true`: the over-budget case tightens
  `KilnCMS.Accounts.AccountThrottle`'s mail budget, whose counters are one
  node-wide ETS table, through `Application.put_env`.
  """
  use KilnCMS.DataCase, async: false

  import Swoosh.TestAssertions

  alias AshAuthentication.Strategy
  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.User
  alias KilnCMS.Security
  alias KilnCMS.TwoFactorFixtures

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
          email: "approve-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp hold!(user), do: Ash.Seed.update!(user, %{hashed_password: RestoreHold.sentinel(@held_at)})

  defp row(user), do: Accounts.get_user!(user.id, authorize?: false)

  defp assert_approval_mail(address) do
    assert_email_sent(fn mail ->
      assert {_name, ^address} = hd(mail.to)
      assert mail.subject =~ "Set a new password"
    end)
  end

  defp events(admin, user_id) do
    admin
    |> then(&Security.list_instance_events!(actor: &1))
    |> Enum.filter(&(&1.type == :restore_hold_approved and &1.target_id == user_id))
  end

  describe "a standing platform admin approving a held account" do
    test "lifts the hold, records it, and mails a password link" do
      admin = user(:admin)
      held = hold!(user(:editor))
      address = to_string(held.email)
      on_exit(fn -> AccountThrottle.reset(address) end)

      assert {:ok, approved} = Accounts.approve_restore_hold(held, actor: admin)
      assert Ash.Resource.get_metadata(approved, :mail) == :sent

      hash = row(held).hashed_password
      refute RestoreHold.held?(hash)
      assert String.starts_with?(hash, "$2")
      refute Bcrypt.verify_pass(@password, hash)

      assert [event] = events(admin, held.id)
      assert event.actor_id == admin.id
      assert event.target_type == "user"
      assert event.metadata["held_since"] == DateTime.to_iso8601(@held_at)

      drain_oban()
      assert_approval_mail(address)
    end

    test "the mailed link sets a password that signs in, and the authenticator is kept" do
      admin = user(:admin)
      {account, _secret} = TwoFactorFixtures.enabled_user(role: :editor)
      held = hold!(account)
      address = to_string(held.email)
      on_exit(fn -> AccountThrottle.reset(address) end)

      {:ok, _approved} = Accounts.approve_restore_hold(held, actor: admin)
      drain_oban()

      assert_email_sent(fn mail ->
        [_, token] = Regex.run(~r{/password-reset/([^"\s<]+)}, mail.html_body)
        send(self(), {:reset_token, token})
        true
      end)

      assert_received {:reset_token, token}
      password = AshAuthentication.Info.strategy!(User, :password)

      assert {:ok, _} =
               Strategy.action(
                 password,
                 :reset,
                 %{
                   "reset_token" => token,
                   "password" => @new_password,
                   "password_confirmation" => @new_password
                 },
                 []
               )

      after_reset = row(held)
      assert Bcrypt.verify_pass(@new_password, after_reset.hashed_password)
      assert %DateTime{} = after_reset.totp_confirmed_at
      assert after_reset.totp_secret == account.totp_secret
    end

    test "approves a held admin, who then counts as one who can sign in" do
      admin = user(:admin)
      held = hold!(user(:admin))
      on_exit(fn -> AccountThrottle.reset(to_string(held.email)) end)

      assert {:ok, approved} = Accounts.approve_restore_hold(held, actor: admin)
      refute RestoreHold.held?(row(approved))
    end

    # The approval stands when the mail cannot go: the console then offers
    # "Send password reset", which works on an account that is not held.
    test "commits over the address's mail budget, and says the mail did not go" do
      previous = Application.get_env(:kiln_cms, AccountThrottle, [])
      Application.put_env(:kiln_cms, AccountThrottle, Keyword.put(previous, :mail_budget, 0))
      on_exit(fn -> Application.put_env(:kiln_cms, AccountThrottle, previous) end)

      admin = user(:admin)
      held = hold!(user(:editor))
      on_exit(fn -> AccountThrottle.reset(to_string(held.email)) end)

      assert {:ok, approved} = Accounts.approve_restore_hold(held, actor: admin)
      assert Ash.Resource.get_metadata(approved, :mail) == :over_budget
      refute RestoreHold.held?(row(held))

      drain_oban()
      assert_no_email_sent()
    end
  end

  describe "refused" do
    test "an editor, a viewer and nobody" do
      held = hold!(user(:editor))

      for actor <- [user(:editor), user(:viewer), nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.approve_restore_hold(held, actor: actor)
      end

      assert RestoreHold.held?(row(held))
    end

    test "a temporary admin" do
      temp =
        user(:editor, %{
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        })

      held = hold!(user(:editor))

      assert {:error, error} = Accounts.approve_restore_hold(held, actor: temp)
      assert Exception.message(error) =~ "standing admin"
      assert RestoreHold.held?(row(held))
    end

    @tag :console_host_declared
    test "a site's admin, who is no platform admin" do
      site = KilnCMS.OrgFixtures.org("hold-site")
      site_admin = user(:viewer)

      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: site_admin.id,
        organization_id: site.id,
        role: :admin
      })

      held = hold!(user(:editor))

      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: held.id,
        organization_id: site.id,
        role: :editor
      })

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.approve_restore_hold(held, actor: site_admin)

      assert RestoreHold.held?(row(held))
    end

    # Without `KILN_CONSOLE_HOST`, a second organization means the console
    # shares an origin with a site, and a platform admin's power writes
    # nothing outside the power-reducing list (ADR 0093).
    test "a platform admin on a console that shares its origin with a site" do
      KilnCMS.OrgFixtures.org("hold-shared")
      admin = user(:admin)
      held = hold!(user(:editor))

      assert {:error, %Ash.Error.Forbidden{}} = Accounts.approve_restore_hold(held, actor: admin)
      assert RestoreHold.held?(row(held))
    end

    test "an account that is not held, whose password stays" do
      admin = user(:admin)
      free = user(:editor)

      assert {:error, error} = Accounts.approve_restore_hold(free, actor: admin)
      assert Exception.message(error) =~ "not held after a restore"
      assert row(free).hashed_password == free.hashed_password
    end

    test "a second approval, which would overwrite the password set since" do
      admin = user(:admin)
      held = hold!(user(:editor))
      on_exit(fn -> AccountThrottle.reset(to_string(held.email)) end)

      {:ok, _approved} = Accounts.approve_restore_hold(held, actor: admin)

      set_since =
        Ash.Seed.update!(row(held), %{hashed_password: Bcrypt.hash_pwd_salt("mine-123456")})

      # The struct the console loaded still carries the sentinel.
      assert {:error, error} = Accounts.approve_restore_hold(held, actor: admin)
      assert Exception.message(error) =~ "not held after a restore"
      assert row(held).hashed_password == set_since.hashed_password
      assert [_one] = events(admin, held.id)
    end

    test "an erased account" do
      admin = user(:admin)
      held = hold!(user(:editor, %{anonymized_at: DateTime.utc_now()}))

      assert {:error, error} = Accounts.approve_restore_hold(held, actor: admin)
      assert Exception.message(error) =~ "erased"
      assert RestoreHold.held?(row(held))
    end
  end

  describe "the generated can_approve_restore_hold?/2" do
    test "is true for a standing admin and false for an editor" do
      held = hold!(user(:editor))

      assert Accounts.can_approve_restore_hold?(user(:admin), held)
      refute Accounts.can_approve_restore_hold?(user(:editor), held)
    end
  end
end
