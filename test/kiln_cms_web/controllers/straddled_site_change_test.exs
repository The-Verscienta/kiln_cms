defmodule KilnCMSWeb.StraddledSiteChangeTest do
  @moduledoc """
  A request resolves its site in the endpoint, then builds a cached body from
  it in a controller. A change of the site's address that commits and busts in
  between must not leave a body of the old address in the cache (#3695).

  Each test splits the request there: it runs `KilnCMSWeb.Plugs.SetTenant`,
  makes the change, then calls the controller with that conn.
  """
  # async: false: the site bodies and hosts are node-wide cache entries.
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.OrgFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.Cache
  alias KilnCMSWeb.Plugs.SetTenant
  alias KilnCMSWeb.Tenant

  setup do
    Cache.bust_published()
    Cache.Hosts.clear()
    on_exit(&Cache.Hosts.clear/0)

    org = org("straddle")
    page = %{title: "P", slug: "p-#{org.slug}", state: :published, org_id: org.id}
    Ash.Seed.seed!(KilnCMS.CMS.Page, page, tenant: org.id)
    %{org: org}
  end

  defp resolved_conn(org) do
    build_conn(:get, "/")
    |> Map.put(:host, "#{org.slug}.#{Tenant.base_host()}")
    |> Plug.Conn.fetch_query_params()
    |> SetTenant.call([])
  end

  defp body(conn, controller), do: conn |> controller.call(:index) |> response(200)

  test "a sitemap of the old address is served once and not stored", %{org: org} do
    straddling = resolved_conn(org)

    moved = "moved-#{System.unique_integer([:positive])}.example.org"
    Accounts.update_organization!(org, %{custom_domain: moved}, authorize?: false)

    old = body(straddling, KilnCMSWeb.SitemapController)
    assert old =~ org.slug <> "." <> Tenant.base_host()
    assert Cache.peek(Cache.sitemap_key(org.id)) == nil

    assert body(resolved_conn(org), KilnCMSWeb.SitemapController) =~ "http://#{moved}"
    assert Cache.peek(Cache.sitemap_key(org.id)) =~ "http://#{moved}"
  end

  for {name, controller, key} <- [
        {"news sitemap", KilnCMSWeb.NewsSitemapController, :news_sitemap_key},
        {"llms.txt", KilnCMSWeb.LlmsController, :llms_key},
        {"feed", KilnCMSWeb.FeedController, :atom},
        {"calendar", KilnCMSWeb.CalendarController, :ics}
      ] do
    test "a #{name} built from a site resolved before the change is not stored", %{org: org} do
      key = key(org, unquote(key))
      straddling = resolved_conn(org)

      moved = "moved-#{System.unique_integer([:positive])}.example.org"
      Accounts.update_organization!(org, %{custom_domain: moved}, authorize?: false)

      body(straddling, unquote(controller))
      assert Cache.peek(key) == nil

      body(resolved_conn(org), unquote(controller))
      assert is_binary(Cache.peek(key))
    end
  end

  defp key(org, format) when format in [:atom, :ics], do: Cache.feed_key(org.id, nil, format)
  defp key(org, name), do: apply(Cache, name, [org.id])
end
