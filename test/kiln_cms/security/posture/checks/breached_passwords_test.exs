defmodule KilnCMS.Security.Posture.Checks.BreachedPasswordsTest do
  @moduledoc """
  `core.breached_passwords` (#2252) against the site's real
  `SitePasswordPolicy` row and the deployment switch.

  `async: false`: the switch (`BREACHED_PASSWORD_CHECK`) is application env.
  """
  use KilnCMS.DataCase, async: false

  # The unreadable-row cases log the refused read on purpose.
  @moduletag :capture_log

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.PostureFixtures

  alias KilnCMS.Accounts.BreachedPassword
  alias KilnCMS.CMS
  alias KilnCMS.Security.Posture.Checks.BreachedPasswords

  setup do
    original = Application.get_env(:kiln_cms, BreachedPassword, [])
    Application.put_env(:kiln_cms, BreachedPassword, Keyword.put(original, :enabled, true))
    on_exit(fn -> Application.put_env(:kiln_cms, BreachedPassword, original) end)

    site = org("pfpw")
    save!(site, :block)
    %{site: site, original: original}
  end

  defp save!(site, policy) do
    CMS.save_site_password_policy!(%{breached_password_policy: policy},
      actor: user(:admin),
      tenant: site
    )
  end

  test ":block passes", %{site: site} do
    assert %{status: :pass, facts: %{admin_policy: "block"}} =
             BreachedPasswords.run(context(site))
  end

  test ":warn warns", %{site: site} do
    save!(site, :warn)
    assert %{status: :warn, facts: %{admin_policy: "warn"}} = BreachedPasswords.run(context(site))
  end

  test ":off fails", %{site: site} do
    save!(site, :off)
    assert %{status: :fail, facts: %{admin_policy: "off"}} = BreachedPasswords.run(context(site))
  end

  test "the deployment switch off fails, whatever the site says", %{
    site: site,
    original: original
  } do
    Application.put_env(:kiln_cms, BreachedPassword, Keyword.put(original, :enabled, false))

    result = BreachedPasswords.run(context(site))
    assert result.status == :fail
    assert result.facts.deployment_enabled == false
    assert result.summary =~ "BREACHED_PASSWORD_CHECK"
  end

  test "a row that cannot be read is unknown, not :warn", %{site: site} do
    result = KilnCMS.OrgSettings.with_actor(nil, fn -> BreachedPasswords.run(context(site)) end)
    assert result.status == :unknown
  end

  describe "the sign_in_check fact (#2407)" do
    test "is false unless the site checks administrators at sign-in, and leaves the status alone",
         %{site: site} do
      assert %{status: :pass, facts: %{sign_in_check: false}} =
               BreachedPasswords.run(context(site))

      CMS.save_site_password_policy!(%{breached_password_policy: :warn, check_on_sign_in: true},
        actor: user(:admin),
        tenant: site
      )

      assert %{status: :warn, facts: %{sign_in_check: true, admin_policy: "warn"}} =
               BreachedPasswords.run(context(site))
    end

    test "is false while the deployment switch is off", %{site: site, original: original} do
      CMS.save_site_password_policy!(%{breached_password_policy: :block, check_on_sign_in: true},
        actor: user(:admin),
        tenant: site
      )

      Application.put_env(:kiln_cms, BreachedPassword, Keyword.put(original, :enabled, false))

      assert %{facts: %{sign_in_check: false, deployment_enabled: false}} =
               BreachedPasswords.run(context(site))
    end

    test "when true under Block or Warn, the summary says so (#3439)", %{site: site} do
      for policy <- [:block, :warn] do
        CMS.save_site_password_policy!(
          %{breached_password_policy: policy, check_on_sign_in: true},
          actor: user(:admin),
          tenant: site
        )

        result = BreachedPasswords.run(context(site))
        assert result.facts.sign_in_check
        assert result.summary =~ ~r/\. Administrators are also checked at sign-in\.$/
      end
    end

    test "when false, the summary does not mention sign-in", %{site: site} do
      for policy <- [:block, :warn] do
        save!(site, policy)
        result = BreachedPasswords.run(context(site))
        refute result.facts.sign_in_check
        refute result.summary =~ "sign-in"
      end
    end

    test "under Off the box changes nothing at sign-in, so neither the fact nor the summary claims it (#3692)",
         %{site: site} do
      CMS.save_site_password_policy!(%{breached_password_policy: :off, check_on_sign_in: true},
        actor: user(:admin),
        tenant: site
      )

      result = BreachedPasswords.run(context(site))
      assert result.status == :fail
      assert %{sign_in_check: false, admin_policy: "off", deployment_enabled: true} = result.facts
      refute result.summary =~ "sign-in"
    end

    test "with no row at all is false", %{original: _original} do
      assert %{facts: %{sign_in_check: false}} = BreachedPasswords.run(context(org("pfpw-none")))
    end
  end
end
