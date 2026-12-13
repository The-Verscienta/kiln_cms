defmodule KilnCMSWeb.RobotsTxtControllerTest do
  @moduledoc """
  `/robots.txt` with a site's own rules (#2469): served per site from its own
  row, never another tenant's, and allow-all rather than a 5xx when the row
  cannot be read.

  `async: false` — the resolver caches in the shared Cachex.
  """
  use KilnCMSWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.CMS
  alias KilnCMS.RobotsTxt
  alias KilnCMSWeb.Tenant

  setup do
    a = org("robots-a")
    b = org("robots-b")

    on_exit(fn ->
      KilnCMS.Cache.bust_robots_txt(a.id)
      KilnCMS.Cache.bust_robots_txt(b.id)
    end)

    %{a: a, b: b}
  end

  defp robots(conn, org), do: conn |> org_conn(org) |> get(~p"/robots.txt")

  test "a site with no rules serves today's file, byte for byte", %{conn: conn, a: a} do
    conn = robots(conn, a)

    assert response(conn, 200) ==
             "User-agent: *\nAllow: /\n\nSitemap: #{Tenant.base_url(a)}/sitemap.xml\n"

    assert response_content_type(conn, :txt)
  end

  test "serves the site's presets and rules, then the sitemap", %{conn: conn, a: a} do
    CMS.save_site_robots!(
      %{
        block_ai_training: true,
        rules: [%{user_agent: "Googlebot", allow: [], disallow: ["/search"]}]
      },
      authorize?: false,
      tenant: a.id
    )

    body = conn |> robots(a) |> response(200)

    assert body =~ "User-agent: GPTBot\n"
    assert body =~ "User-agent: Googlebot\nDisallow: /search\n"
    assert body =~ "User-agent: *\nAllow: /\n"
    assert String.ends_with?(body, "Sitemap: #{Tenant.base_url(a)}/sitemap.xml\n")
  end

  test "one site's rules never appear on another's", %{conn: conn, a: a, b: b} do
    CMS.save_site_robots!(
      %{
        block_ai_agents: true,
        rules: [%{user_agent: "bingbot", allow: [], disallow: ["/site-a-only/"]}]
      },
      authorize?: false,
      tenant: a.id
    )

    # Warm site A's cache first, so a shared key would leak into B.
    assert conn |> robots(a) |> response(200) =~ "/site-a-only/"

    body_b = build_conn() |> robots(b) |> response(200)
    refute body_b =~ "site-a-only"
    refute body_b =~ "GPTBot"
    refute body_b =~ "OAI-SearchBot"
    assert body_b == "User-agent: *\nAllow: /\n\nSitemap: #{Tenant.base_url(b)}/sitemap.xml\n"
  end

  test "a save is served on the next request", %{conn: conn, a: a} do
    refute conn |> robots(a) |> response(200) =~ "GPTBot"

    CMS.save_site_robots!(%{block_ai_training: true}, authorize?: false, tenant: a.id)

    assert build_conn() |> robots(a) |> response(200) =~ "User-agent: GPTBot\n"
  end

  test "an unreadable row is served as allow-all with 200, not kept", %{conn: conn, a: a} do
    CMS.save_site_robots!(%{block_ai_training: true}, authorize?: false, tenant: a.id)
    KilnCMS.Cache.bust_robots_txt(a.id)

    log =
      capture_log(fn ->
        conn =
          RobotsTxt.with_read(fn _org_id -> {:error, :pool_timeout} end, fn -> robots(conn, a) end)

        assert response(conn, 200) ==
                 "User-agent: *\nAllow: /\n\nSitemap: #{Tenant.base_url(a)}/sitemap.xml\n"

        assert get_resp_header(conn, "cache-control") == ["no-store"]
      end)

    assert log =~ "robots.txt"
    # Recovered on the next request.
    assert build_conn() |> robots(a) |> response(200) =~ "User-agent: GPTBot\n"
  end
end
