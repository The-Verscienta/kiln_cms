defmodule KilnCMS.Accounts.ConsoleOriginTrackingTest do
  @moduledoc """
  The platform-admin refusal (ADR 0093) where the node keeps an
  organization-count verdict (`KilnCMSWeb.Tenant.OrgCount`), and with the
  real `KILN_CONSOLE_HOST` setting rather than the test seam.

  `async: false`: it writes `:tenant_org_tracking`, the `OrgCount` verdict and
  `:console_host`, all VM-global.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Checks.PlatformAdmin
  alias KilnCMS.Test.QueryCounting
  alias KilnCMSWeb.Tenant
  alias KilnCMSWeb.Tenant.OrgCount

  setup do
    tracking = Application.get_env(:kiln_cms, :tenant_org_tracking)
    console = Application.get_env(:kiln_cms, :console_host)
    verdict = OrgCount.verdict()

    on_exit(fn ->
      restore(:tenant_org_tracking, tracking)
      restore(:console_host, console)
      OrgCount.put(verdict)
    end)

    admin =
      Ash.Seed.seed!(Accounts.User, %{
        email: "cot-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{admin: admin}
  end

  defp restore(key, nil), do: Application.delete_env(:kiln_cms, key)
  defp restore(key, value), do: Application.put_env(:kiln_cms, key, value)

  defp write,
    do: %{
      resource: Accounts.User,
      action: Ash.Resource.Info.action(Accounts.User, :manage_access)
    }

  test "a :multi verdict refuses with one organization counted, and reads nothing", %{
    admin: admin
  } do
    Application.put_env(:kiln_cms, :tenant_org_tracking, true)
    OrgCount.put(:multi)

    {matched?, queries} =
      QueryCounting.queries(fn -> PlatformAdmin.match?(admin, write(), []) end)

    refute matched?
    assert queries == []
  end

  test "an :unknown verdict refuses", %{admin: admin} do
    Application.put_env(:kiln_cms, :tenant_org_tracking, true)
    OrgCount.put(:unknown)
    refute PlatformAdmin.match?(admin, write(), [])
  end

  test "a :single verdict counts, and one organization allows", %{admin: admin} do
    Application.put_env(:kiln_cms, :tenant_org_tracking, true)
    OrgCount.put(:single)
    assert PlatformAdmin.match?(admin, write(), [])
  end

  test "KILN_CONSOLE_HOST set allows with a :multi verdict, and reads nothing", %{admin: admin} do
    Application.put_env(:kiln_cms, :tenant_org_tracking, true)
    OrgCount.put(:multi)
    Application.put_env(:kiln_cms, :console_host, "console.example.test")

    {matched?, queries} =
      QueryCounting.queries(fn -> PlatformAdmin.match?(admin, write(), []) end)

    assert matched?
    assert queries == []
    assert Tenant.console_origin_refusal() == nil
  end
end
