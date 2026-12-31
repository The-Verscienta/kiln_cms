defmodule KilnCMSWeb.Plugs.E2EAllowlistTest do
  @moduledoc false
  # Rewrites the VM-global `:trusted_proxies`, which every request reads, so not
  # async.
  use KilnCMS.DataCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]
  import Plug.Test
  import Plug.Conn

  alias KilnCMS.Accounts
  alias KilnCMS.Security.AdminAllowlist
  alias KilnCMSWeb.Plugs.E2EAllowlist

  setup do
    previous = Application.get_env(:kiln_cms, :trusted_proxies, [])
    on_exit(fn -> Application.put_env(:kiln_cms, :trusted_proxies, previous) end)
    Application.put_env(:kiln_cms, :trusted_proxies, [])

    %{site: org("e2eal")}
  end

  defp member(site, role) do
    user =
      Ash.Seed.seed!(Accounts.User, %{
        email: "e2eal-#{System.unique_integer([:positive])}@example.com",
        hashed_password: "x",
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: site.id,
      user_id: user.id,
      role: role
    })

    user
  end

  defp call(method, site, user, params) do
    conn(method, "/", Map.put_new(params, "address", "203.0.113.9"))
    |> assign(:current_org, site)
    |> assign(:current_user, user)
    |> E2EAllowlist.call(E2EAllowlist.init([]))
  end

  test "POST puts both in force, and answers with what they were", %{site: site} do
    admin = member(site, :admin)
    new = %{"cidrs" => ["203.0.113.0/24"], "trusted_proxies" => ["127.0.0.1/32"]}

    conn = call(:post, site, admin, new)
    assert conn.status == 200
    assert conn.halted
    none = %{"cidrs" => [], "trusted_proxies" => []}
    assert %{"was" => ^none} = Jason.decode!(conn.resp_body)
    assert AdminAllowlist.check(site.id, {198, 51, 100, 9}) == :not_listed
    assert AdminAllowlist.check(site.id, {203, 0, 113, 9}) == :allowed
    assert Application.get_env(:kiln_cms, :trusted_proxies) == ["127.0.0.1/32"]

    conn = call(:post, site, admin, none)
    assert %{"was" => ^new} = Jason.decode!(conn.resp_body)
    assert AdminAllowlist.check(site.id, {198, 51, 100, 9}) == :allowed
    assert Application.get_env(:kiln_cms, :trusted_proxies) == []
  end

  test "refuses anybody but the site's admin, and a list that would lock them out", %{
    site: site
  } do
    new = %{"cidrs" => ["203.0.113.0/24"], "trusted_proxies" => ["127.0.0.1/32"]}

    for user <- [nil, member(site, :editor)] do
      assert call(:post, site, user, new).status in [403, 422]
    end

    admin = member(site, :admin)
    assert call(:post, site, admin, Map.put(new, "address", "198.51.100.9")).status == 422
    assert call(:post, site, admin, %{new | "cidrs" => ["127.0.0.1/32"]}).status == 422
    assert call(:post, site, admin, Map.put(new, "address", "nowhere")).status == 400
    assert call(:post, site, admin, %{"cidrs" => "all"}).status == 400
    assert call(:get, site, admin, new).status == 405

    assert AdminAllowlist.policy(site.id) == :off
    assert Application.get_env(:kiln_cms, :trusted_proxies) == []
  end
end
