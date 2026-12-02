defmodule KilnCMS.Accounts.SignInAlertEscapeTest do
  @moduledoc """
  The default site's name reaches the sign-in alert mails as text, never as
  markup (GHSA-rwmj-grpp-7943). An admin of the default site sets
  `SiteBranding.site_name`, and the "Unusual sign-in activity" mail goes to
  any account whose sign-in budget anyone can fill, so HTML in the name would
  be HTML in a genuine instance mail to every account.

  `async: false`: it writes the default org's branding row and busts the
  shared branding cache.
  """
  use KilnCMS.DataCase, async: false

  import Swoosh.TestAssertions

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.SignInAlert
  alias KilnCMS.CMS

  @moduletag :capture_log

  @hostile ~s(</p><p><a href="https://attacker.example/unlock">Lift the pause</a></p><img src="https://attacker.example/t.gif"><p>)

  setup do
    org = Accounts.default_org_id()
    CMS.save_site_branding!(%{site_name: @hostile}, authorize?: false, tenant: org)
    KilnCMS.Cache.bust_branding(org)
    on_exit(fn -> KilnCMS.Cache.bust_branding(org) end)

    user =
      Ash.Seed.seed!(Accounts.User, %{
        email: "esc-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    on_exit(fn -> AccountThrottle.reset(to_string(user.email)) end)
    %{user: user}
  end

  defp assert_escaped(mail) do
    refute mail.html_body =~ "attacker.example/unlock\">"
    refute mail.html_body =~ "<img src"
    refute mail.html_body =~ "<a href=\"https://attacker.example"
    assert mail.html_body =~ "&lt;a href=&quot;https://attacker.example/unlock&quot;&gt;"
  end

  test "the unusual sign-in activity mail", %{user: user} do
    assert :ok = SignInAlert.account_locked(to_string(user.email))
    drain_oban()
    assert_email_sent(&assert_escaped/1)
  end

  test "the two-factor sign-in blocked mail", %{user: user} do
    assert :ok = SignInAlert.second_factor_locked(user)
    drain_oban()
    assert_email_sent(&assert_escaped/1)
  end

  test "the two-factor settings changes blocked mail", %{user: user} do
    assert :ok = SignInAlert.settings_second_factor_locked(user)
    drain_oban()
    assert_email_sent(&assert_escaped/1)
  end
end
