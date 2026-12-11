defmodule KilnCMS.Accounts.AdminSignInUnlockTest do
  @moduledoc """
  `User.:lift_sign_in_pause` (#2511): a standing platform admin lifts a
  member's sign-in pause from the console, and the site's security log says
  who did.

  `async: false`: it lowers `AccountThrottle`'s budget with
  `Application.put_env/3`, which is node-wide.
  """
  use KilnCMS.DataCase, async: false

  @moduletag :capture_log
  # Some tests make a second site; the console-origin refusal (ADR 0093) would
  # then refuse every platform-admin write, which is not what they test.
  @moduletag :console_host_declared

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Accounts.User
  alias KilnCMS.Security
  alias KilnCMS.Security.Recorder

  @budget 3

  setup do
    original = Application.get_env(:kiln_cms, AccountThrottle, [])
    Application.put_env(:kiln_cms, AccountThrottle, Keyword.put(original, :budget, @budget))
    on_exit(fn -> Application.put_env(:kiln_cms, AccountThrottle, original) end)
    KilnCMS.ChallengeFixtures.pin_windows!([:account])
  end

  defp user!(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "lift-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp pause!(user),
    do: Enum.each(1..@budget, fn _ -> AccountThrottle.consume(to_string(user.email)) end)

  defp paused?(user), do: AccountThrottle.sign_in_paused?(to_string(user.email))

  defp ctx(org_id \\ Accounts.default_org_id()) do
    %{
      Recorder.tenant_key() => org_id,
      Recorder.context_key() => %{ip: "203.0.113.5", user_agent: nil}
    }
  end

  defp lift(user, actor, org_id \\ Accounts.default_org_id()),
    do: Accounts.lift_user_sign_in_pause(user.id, actor: actor, context: ctx(org_id))

  defp events(org_id \\ Accounts.default_org_id()) do
    [authorize?: false, tenant: org_id, page: [limit: 200]]
    |> Security.list_events!()
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :sign_in_pause_lifted))
  end

  defp message({:error, error}), do: Exception.message(error)

  test "a standing platform admin lifts a member's pause, and the site's log records it" do
    admin = user!(:admin)
    subject = user!(:editor)
    pause!(subject)

    assert {:ok, :lifted} = lift(subject, admin)
    refute paused?(subject)

    assert [event] = events()
    assert event.actor_id == admin.id
    assert event.target_type == "user"
    assert event.target_id == subject.id
    assert event.metadata == %{"was_locked" => "true"}
    assert event.ip == "203.0.113.5"
  end

  test "lifts only the sign-in counter, as the emailed link does" do
    admin = user!(:admin)
    subject = user!(:editor)
    address = to_string(subject.email)
    pause!(subject)
    AccountThrottle.spend_free_attempt(address, 1)
    AccountThrottle.consume_second_factor(subject.id)

    free = ThrottleStore.spent("challenge:free_signin", AccountThrottle.digest(address))
    second = ThrottleStore.spent("2fa", AccountThrottle.digest(subject.id))

    assert {:ok, :lifted} = lift(subject, admin)
    assert ThrottleStore.spent("challenge:free_signin", AccountThrottle.digest(address)) == free
    assert ThrottleStore.spent("2fa", AccountThrottle.digest(subject.id)) == second
  end

  test "an account that was not paused is :not_paused, and still recorded" do
    admin = user!(:admin)
    subject = user!(:editor)

    assert {:ok, :not_paused} = lift(subject, admin)
    assert [%{metadata: %{"was_locked" => "false"}}] = events()
  end

  test "refuses an account that is not a member of the console's site, and records nothing" do
    admin = user!(:admin)
    site = KilnCMS.OrgFixtures.org("lift-other")
    subject = user!(:editor)
    pause!(subject)

    assert {:error, %Ash.Error.Invalid{}} = result = lift(subject, admin, site.id)
    assert message(result) =~ "not a member of this site"
    assert paused?(subject)
    assert events(site.id) == []
  end

  test "lifts a member of a non-default site on that site" do
    admin = user!(:admin)
    site = KilnCMS.OrgFixtures.org("lift-member")
    subject = user!(:editor)

    Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
      user_id: subject.id,
      organization_id: site.id,
      role: :editor
    })

    pause!(subject)

    assert {:ok, :lifted} = lift(subject, admin, site.id)
    assert [_event] = events(site.id)
    assert events() == []
  end

  test "refuses an erased account" do
    admin = user!(:admin)
    subject = user!(:editor, %{anonymized_at: DateTime.utc_now()})

    assert {:error, %Ash.Error.Invalid{}} = result = lift(subject, admin)
    assert message(result) =~ "erased"
  end

  test "refuses a temporary admin, whose grant would otherwise lift any account's bound" do
    grantee =
      user!(:editor, %{
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      })

    subject = user!(:admin)
    pause!(subject)

    assert {:error, %Ash.Error.Invalid{}} = result = lift(subject, grantee)
    assert message(result) =~ "standing admin"
    assert paused?(subject)
  end

  test "is forbidden to an editor, a viewer and an anonymous caller" do
    subject = user!(:editor)
    pause!(subject)

    for actor <- [user!(:editor), user!(:viewer), nil] do
      assert {:error, %Ash.Error.Forbidden{}} = lift(subject, actor)
    end

    assert paused?(subject)
    refute Accounts.can_lift_user_sign_in_pause?(user!(:editor), subject.id)
    assert Accounts.can_lift_user_sign_in_pause?(user!(:admin), subject.id)
  end
end
