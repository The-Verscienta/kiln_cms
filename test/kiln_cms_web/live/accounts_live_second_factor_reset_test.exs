defmodule KilnCMSWeb.AccountsLiveSecondFactorResetTest do
  @moduledoc """
  "Reset two-step sign-in" on `/editor/accounts/:id` (#2536): the confirmed
  button, the reasons it is off, and the admin's own step-up, which asks for a
  code when the session's second-factor mark is older than 15 minutes.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log
  # Some tests make a second site; the console-origin refusal (ADR 0093) would
  # then refuse every platform-admin write, which is not what they test.
  @moduletag :console_host_declared

  import KilnCMS.SecondFactorFixtures, only: [jwt: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Passkey
  alias KilnCMS.Accounts.User
  alias KilnCMS.TwoFactorFixtures

  defp seeded(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "reset-live-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp passkey!(user) do
    Ash.Seed.seed!(Passkey, %{
      user_id: user.id,
      name: "Key",
      credential_id: "reset-live-#{System.unique_integer([:positive])}",
      public_key: <<1, 2, 3>>,
      sign_count: 0
    })
  end

  # A member who lost everything: an authenticator app, recovery codes, a passkey.
  defp locked_out! do
    {person, _secret} = TwoFactorFixtures.enabled_user(role: :editor)
    {person, _codes} = TwoFactorFixtures.with_recovery_codes(person)
    passkey!(person)
    person
  end

  # Signed in, the session marked as having verified a second factor `ago`
  # seconds ago (nil: not at all), as `KilnCMSWeb.SignInMarker` leaves it.
  defp session(conn, user, ago) do
    token = jwt(user)
    {:ok, %{"jti" => jti}} = AshAuthentication.Jwt.peek(token)
    marker = %{"jti" => jti, "method" => "password"}

    marker =
      if ago,
        do: Map.put(marker, "second_factor_at", System.system_time(:second) - ago),
        else: marker

    Phoenix.ConnTest.init_test_session(conn, %{"user_token" => token, "sign_in" => marker})
  end

  defp admin_with_app do
    TwoFactorFixtures.enabled_user(
      role: :admin,
      inserted_at: KilnCMS.SecondFactorFixtures.long_ago()
    )
  end

  defp factors(person),
    do: Accounts.second_factors(Accounts.get_user!(person.id, authorize?: false))

  test "a fresh session resets at once, after the confirmation", %{conn: conn} do
    {admin, _secret} = admin_with_app()
    person = locked_out!()

    {:ok, view, _html} = conn |> session(admin, 60) |> live(~p"/editor/accounts/#{person.id}")

    assert has_element?(view, "#reset-second-factor[data-confirm]")
    refute has_element?(view, "#reset-second-factor[disabled]")

    assert view |> element("#reset-second-factor-hint") |> render() =~
             "lost their authenticator app"

    html = view |> element("#reset-second-factor") |> render_click()

    assert html =~ "Two-step sign-in reset for"
    assert factors(person) == %{totp?: false, passkeys: 0}
    refute has_element?(view, "#reset-second-factor-confirm")
    # Nothing left, so the button is off now and says why.
    assert has_element?(view, "#reset-second-factor[disabled]")
    assert view |> element("#reset-second-factor-hint") |> render() =~ "no second factor to reset"
  end

  test "an older session is asked for a code from the admin's app first", %{conn: conn} do
    {admin, secret} = admin_with_app()
    person = locked_out!()

    {:ok, view, _html} =
      conn |> session(admin, 20 * 60) |> live(~p"/editor/accounts/#{person.id}")

    view |> element("#reset-second-factor") |> render_click()

    assert factors(person).passkeys == 1
    assert has_element?(view, "#reset-second-factor-confirm #reset-second-factor-code")

    view
    |> form("#reset-second-factor-confirm", %{"code" => "000000"})
    |> render_submit()

    assert has_element?(view, "#reset-second-factor-error")
    assert factors(person).passkeys == 1

    view
    |> form("#reset-second-factor-confirm", %{"code" => TwoFactorFixtures.current_code(secret)})
    |> render_submit()

    assert factors(person) == %{totp?: false, passkeys: 0}
    refute has_element?(view, "#reset-second-factor-confirm")
  end

  test "an account erased since the page loaded reloads it, to the note (#3023)", %{conn: conn} do
    {admin, _secret} = admin_with_app()
    person = locked_out!()

    {:ok, view, _html} = conn |> session(admin, 60) |> live(~p"/editor/accounts/#{person.id}")
    refute has_element?(view, "#account-erased")

    Accounts.anonymize_user!(Accounts.get_user!(person.id, authorize?: false), actor: admin)
    view |> element("#reset-second-factor") |> render_click()

    assert has_element?(view, "#flash-error", "This account was erased after this page loaded")
    assert has_element?(view, "#account-erased")
    refute has_element?(view, "#access-form")
  end

  test "the confirmation can be cancelled", %{conn: conn} do
    {admin, _secret} = admin_with_app()
    person = locked_out!()

    {:ok, view, _html} = conn |> session(admin, nil) |> live(~p"/editor/accounts/#{person.id}")

    view |> element("#reset-second-factor") |> render_click()
    assert has_element?(view, "#reset-second-factor-confirm")

    view |> element("#reset-second-factor-confirm button", "Cancel") |> render_click()
    refute has_element?(view, "#reset-second-factor-confirm")
    assert factors(person).passkeys == 1
  end

  test "is off on the admin's own account, pointing to Settings", %{conn: conn} do
    {admin, _secret} = admin_with_app()

    {:ok, view, _html} = conn |> session(admin, 60) |> live(~p"/editor/accounts/#{admin.id}")

    assert has_element?(view, "#reset-second-factor[disabled]")
    assert view |> element("#reset-second-factor-hint") |> render() =~ "your own account"
  end

  test "is off for an account that is not a member of this site", %{conn: conn} do
    {admin, _secret} = admin_with_app()
    person = locked_out!()
    site = KilnCMS.OrgFixtures.org("reset-elsewhere")

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      user_id: person.id,
      organization_id: site.id,
      role: :viewer
    })

    {:ok, view, _html} = conn |> session(admin, 60) |> live(~p"/editor/accounts/#{person.id}")

    assert has_element?(view, "#reset-second-factor[disabled]")
    assert view |> element("#reset-second-factor-hint") |> render() =~ "member of this site"

    # A pushed event is refused by the action all the same.
    render_click(view, "reset_second_factor", %{})
    assert factors(person).passkeys == 1
  end

  test "is off for an account with no second factor", %{conn: conn} do
    {admin, _secret} = admin_with_app()
    person = seeded(:editor)

    {:ok, view, _html} = conn |> session(admin, 60) |> live(~p"/editor/accounts/#{person.id}")

    assert has_element?(view, "#reset-second-factor[disabled]")
    assert view |> element("#reset-second-factor-hint") |> render() =~ "no second factor to reset"
  end

  test "is off for a temporary platform admin, and the action refuses one", %{conn: conn} do
    {temp, _secret} =
      TwoFactorFixtures.enabled_user(
        role: :editor,
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second),
        inserted_at: KilnCMS.SecondFactorFixtures.long_ago()
      )

    person = locked_out!()

    {:ok, view, _html} = conn |> session(temp, 60) |> live(~p"/editor/accounts/#{person.id}")

    assert has_element?(view, "#reset-second-factor[disabled]")
    assert view |> element("#reset-second-factor-hint") |> render() =~ "standing platform admin"

    render_click(view, "reset_second_factor", %{})
    assert factors(person).passkeys == 1
  end

  describe "another platform admin's account (#3844)" do
    defp locked_out_admin!(attrs) do
      {person, _secret} = TwoFactorFixtures.enabled_user(attrs)
      {person, _codes} = TwoFactorFixtures.with_recovery_codes(person)
      passkey!(person)
      person
    end

    test "a standing one has no Reset button, and the panel names the server command",
         %{conn: conn} do
      {admin, _secret} = admin_with_app()
      target = locked_out_admin!(role: :admin)

      {:ok, view, _html} = conn |> session(admin, 60) |> live(~p"/editor/accounts/#{target.id}")

      refute has_element?(view, "#reset-second-factor")
      hint = view |> element("#reset-second-factor-hint") |> render()
      assert hint =~ "platform admin"
      assert hint =~ "KilnCMS.Release.reset_second_factor"
      assert factors(target) == %{totp?: true, passkeys: 1}
    end

    test "one with a live temporary platform grant has none either", %{conn: conn} do
      {admin, _secret} = admin_with_app()

      target =
        locked_out_admin!(
          role: :editor,
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      {:ok, view, _html} = conn |> session(admin, 60) |> live(~p"/editor/accounts/#{target.id}")

      refute has_element?(view, "#reset-second-factor")
    end

    test "granted after the page loaded: refused, and the page reloads without the button",
         %{conn: conn} do
      {admin, _secret} = admin_with_app()
      target = locked_out!()

      {:ok, view, _html} = conn |> session(admin, 60) |> live(~p"/editor/accounts/#{target.id}")
      assert has_element?(view, "#reset-second-factor")

      Ash.Seed.update!(target, %{role: :admin})

      html = view |> element("#reset-second-factor") |> render_click()

      assert html =~ "reset on the server, not here"
      refute has_element?(view, "#reset-second-factor")
      assert factors(target) == %{totp?: true, passkeys: 1}
    end

    test "your own account keeps its disabled button and the pointer to Settings",
         %{conn: conn} do
      {admin, _secret} = admin_with_app()

      {:ok, view, _html} = conn |> session(admin, 60) |> live(~p"/editor/accounts/#{admin.id}")

      assert has_element?(view, "#reset-second-factor[disabled]")
      assert view |> element("#reset-second-factor-hint") |> render() =~ "Settings"
    end
  end
end
