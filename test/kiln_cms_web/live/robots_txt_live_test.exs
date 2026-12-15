defmodule KilnCMSWeb.RobotsTxtLiveTest do
  @moduledoc """
  `/editor/robots-txt` (#2469): the admin gate, the presets and rules saved
  into the served file, the refusal of a forged line, a switch that does not
  wipe the rules, and reset.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password1234!"

  setup do
    org = org("robotslive")
    on_exit(fn -> KilnCMS.Cache.bust_robots_txt(org.id) end)
    %{org: org}
  end

  test "turns away a non-admin", %{conn: conn} do
    for role <- [:editor, :viewer] do
      assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
               conn |> log_in(authed_user(role)) |> live(~p"/editor/robots-txt")
    end
  end

  test "shows today's allow-all file before anything is set", %{conn: conn, org: org} do
    {:ok, _lv, html} = admin_live(conn, org)
    assert html =~ "robots-txt-preview"
    assert html =~ "User-agent: *\nAllow: /"
    refute html =~ "Reset robots.txt"
  end

  test "saves a preset and a rule, and the page shows the file as served",
       %{conn: conn, org: org} do
    {:ok, lv, _html} = admin_live(conn, org)
    lv |> element("#robots-add-rule") |> render_click()

    html =
      lv
      |> form("#robots-txt-form",
        robots: %{
          "block_ai_training" => "true",
          "block_ai_agents" => "false",
          "rules" => %{
            "0" => %{
              "user_agent" => " Googlebot ",
              "allow" => "",
              "disallow" => "/search\r\n\r\n/drafts/ \r\n"
            }
          }
        }
      )
      |> render_submit()

    assert html =~ "robots.txt saved."
    assert html =~ "User-agent: GPTBot"
    assert html =~ "User-agent: Googlebot\nDisallow: /search\nDisallow: /drafts/"

    assert {:ok, [row]} = CMS.list_site_robots(tenant: org, authorize?: false)
    assert row.block_ai_training
    refute row.block_ai_agents
    assert [%{user_agent: "Googlebot", allow: [], disallow: ["/search", "/drafts/"]}] = row.rules

    body = build_conn() |> org_conn(org) |> get(~p"/robots.txt") |> response(200)
    assert body =~ "User-agent: Googlebot\nDisallow: /search\n"
  end

  test "the second switch turns the first on with it", %{conn: conn, org: org} do
    {:ok, lv, _html} = admin_live(conn, org)

    lv
    |> form("#robots-txt-form", robots: %{"block_ai_agents" => "true"})
    |> render_submit()

    assert {:ok, [row]} = CMS.list_site_robots(tenant: org, authorize?: false)
    assert row.block_ai_agents
    assert row.block_ai_training
  end

  test "unticking the second switch keeps the first on", %{conn: conn, org: org} do
    CMS.save_site_robots!(%{block_ai_training: true, block_ai_agents: true},
      authorize?: false,
      tenant: org.id
    )

    {:ok, lv, _html} = admin_live(conn, org)

    lv
    |> form("#robots-txt-form", robots: %{"block_ai_agents" => "false"})
    |> render_submit()

    assert {:ok, [row]} = CMS.list_site_robots(tenant: org, authorize?: false)
    refute row.block_ai_agents
    assert row.block_ai_training
  end

  test "flipping a switch keeps the saved rules", %{conn: conn, org: org} do
    CMS.save_site_robots!(
      %{rules: [%{user_agent: "bingbot", allow: [], disallow: ["/keep/"]}]},
      authorize?: false,
      tenant: org.id
    )

    {:ok, lv, html} = admin_live(conn, org)
    assert html =~ "/keep/"

    lv
    |> form("#robots-txt-form", robots: %{"block_ai_training" => "true"})
    |> render_submit()

    assert {:ok, [row]} = CMS.list_site_robots(tenant: org, authorize?: false)
    assert row.block_ai_training
    assert [%{user_agent: "bingbot", disallow: ["/keep/"]}] = row.rules
  end

  test "a # that would cut a path short is refused, and nothing is saved",
       %{conn: conn, org: org} do
    {:ok, lv, _html} = admin_live(conn, org)
    lv |> element("#robots-add-rule") |> render_click()

    html =
      lv
      |> form("#robots-txt-form",
        robots: %{
          "rules" => %{
            "0" => %{"user_agent" => "Googlebot", "allow" => "", "disallow" => "/a#b"}
          }
        }
      )
      |> render_submit()

    assert html =~ "starting with /"
    assert {:ok, []} = CMS.list_site_robots(tenant: org, authorize?: false)
  end

  test "a path too long is refused, naming its box (#3859)", %{conn: conn, org: org} do
    {:ok, lv, _html} = admin_live(conn, org)
    lv |> element("#robots-add-rule") |> render_click()

    html =
      lv
      |> form("#robots-txt-form",
        robots: %{
          "rules" => %{
            "0" => %{
              "user_agent" => "Googlebot",
              "allow" => "",
              "disallow" => "/" <> String.duplicate("a", 250)
            }
          }
        }
      )
      |> render_submit()

    assert html =~ "Disallow: length must be less than or equal to 200."
    refute html =~ "Invalid value provided"
    assert {:ok, []} = CMS.list_site_robots(tenant: org, authorize?: false)
  end

  test "a forged rule row sent around the form is refused", %{conn: conn, org: org} do
    {:ok, lv, _html} = admin_live(conn, org)

    html =
      render_submit(lv, "save", %{
        "robots" => %{
          "rules" => %{
            "0" => %{"user_agent" => "Googlebot\nUser-agent: *", "disallow" => "/"}
          }
        }
      })

    assert html =~ "user-agent token"
    assert {:ok, []} = CMS.list_site_robots(tenant: org, authorize?: false)
  end

  test "a rule can be removed before saving", %{conn: conn, org: org} do
    {:ok, lv, _html} = admin_live(conn, org)
    lv |> element("#robots-add-rule") |> render_click()
    assert has_element?(lv, "#robots-rule-0")

    lv |> element("#robots-rule-0 button[phx-click=remove_rule]") |> render_click()
    refute has_element?(lv, "#robots-rule-0")
  end

  test "reset drops the row, and every crawler is allowed again", %{conn: conn, org: org} do
    CMS.save_site_robots!(%{block_ai_training: true}, authorize?: false, tenant: org.id)

    {:ok, lv, _html} = admin_live(conn, org)
    html = lv |> element("button", "Reset robots.txt") |> render_click()

    assert html =~ "Every crawler is allowed again."
    assert {:ok, []} = CMS.list_site_robots(tenant: org, authorize?: false)
    refute build_conn() |> org_conn(org) |> get(~p"/robots.txt") |> response(200) =~ "GPTBot"
  end

  defp admin_live(conn, org) do
    conn |> org_conn(org) |> log_in(authed_user(:admin)) |> live(~p"/editor/robots-txt")
  end

  defp authed_user(role) do
    email = "robotslive-#{role}-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end
end
