defmodule KilnCMSWeb.IndexNowLiveTest do
  @moduledoc """
  `/editor/indexnow` (#2257): the admin gate, turning IndexNow on (which shows
  the key and the key file), rotating the key, and the status of the last
  submission.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password1234!"

  setup do
    %{org: org("indexnowlive")}
  end

  test "turns away a non-admin", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
             conn |> log_in(authed_user(:editor)) |> live(~p"/editor/indexnow")
  end

  test "says when the deployment does not submit", %{conn: conn, org: org} do
    {:ok, _lv, html} = admin_live(conn, org)
    assert html =~ "does not submit to IndexNow"
    refute html =~ "index-now-key-value"
  end

  test "turning it on generates the key and links the key file", %{conn: conn, org: org} do
    {:ok, lv, _html} = admin_live(conn, org)

    html =
      lv |> form("#index-now-form", index_now: %{"enabled" => "true"}) |> render_submit()

    assert html =~ "IndexNow is on."
    assert {:ok, [row]} = CMS.list_site_index_now(tenant: org.id, authorize?: false)
    assert row.enabled
    assert html =~ row.key
    assert html =~ "/indexnow.txt"

    html = lv |> element("#index-now-regenerate") |> render_click()
    assert html =~ "New key generated."
    assert {:ok, [rotated]} = CMS.list_site_index_now(tenant: org.id, authorize?: false)
    refute rotated.key == row.key
    assert html =~ rotated.key
  end

  test "shows the last failure and the backoff", %{conn: conn, org: org} do
    row = CMS.save_site_index_now!(%{enabled: true}, authorize?: false, tenant: org.id)

    CMS.record_index_now_submission!(
      row,
      %{
        last_submitted_at: DateTime.utc_now(),
        last_outcome: :failed,
        last_http_status: 429,
        last_error: "HTTP 429: the engine asked us to slow down.",
        last_url_count: 3,
        consecutive_failures: 2,
        next_attempt_after: DateTime.add(DateTime.utc_now(), 600, :second)
      },
      authorize?: false,
      tenant: org.id
    )

    {:ok, _lv, html} = admin_live(conn, org)
    assert html =~ "Failed"
    assert html =~ "asked us to slow down"
    assert html =~ "2 failures in a row"
  end

  describe "the Dropped row" do
    test "gives both reasons for one URL and for several (#3895)", %{conn: conn, org: org} do
      row = dropped(org, 1)
      {:ok, lv, _html} = admin_live(conn, org)

      assert has_element?(
               lv,
               "#index-now-dropped",
               "1 URL was dropped: it waited more than a week, or its host is no longer this site's."
             )

      dropped(org, 2, row)
      {:ok, lv, _html} = admin_live(conn, org)

      assert has_element?(
               lv,
               "#index-now-dropped",
               "2 URLs were dropped: they waited more than a week, or their host is no longer this site's."
             )
    end

    test "is not shown when nothing was dropped", %{conn: conn, org: org} do
      dropped(org, 0)
      {:ok, lv, _html} = admin_live(conn, org)
      assert has_element?(lv, "#index-now-status")
      refute has_element?(lv, "#index-now-dropped")
    end

    test "is translated, singular and plural", %{conn: conn, org: org} do
      row = dropped(org, 1)
      {:ok, lv, _html} = admin_live(conn, org, "fr")
      assert has_element?(lv, "#index-now-dropped", "1 URL a été abandonnée")

      dropped(org, 2, row)
      {:ok, lv, _html} = admin_live(conn, org, "fr")
      assert has_element?(lv, "#index-now-dropped", "2 URL ont été abandonnées")
    end
  end

  describe "a batch the engine refused for good (#3986)" do
    test "is said to be dropped, for one URL and for several", %{conn: conn, org: org} do
      row = failed(org, 422, 1)
      {:ok, lv, _html} = admin_live(conn, org)

      assert has_element?(
               lv,
               "#index-now-refused",
               "The search engine refused this batch, so its URL was dropped and won't be sent again. A page is queued again when it next changes."
             )

      failed(org, 400, 2, row)
      {:ok, lv, _html} = admin_live(conn, org)

      assert has_element?(
               lv,
               "#index-now-refused",
               "so its 2 URLs were dropped and won't be sent again."
             )

      refute has_element?(lv, "#index-now-dropped")
    end

    test "is not said while the batch stays queued, or after a success", %{conn: conn, org: org} do
      row = failed(org, 429, 2)

      for status <- [429, 403, 503, nil] do
        failed(org, status, 2, row)
        {:ok, lv, _html} = admin_live(conn, org)
        assert has_element?(lv, "#index-now-status", "Failed")
        refute has_element?(lv, "#index-now-refused")
      end

      record(row, org, %{last_outcome: :ok, last_http_status: 200, last_url_count: 2})
      {:ok, lv, _html} = admin_live(conn, org)
      assert has_element?(lv, "#index-now-status", "Accepted")
      refute has_element?(lv, "#index-now-refused")
    end

    test "is translated, singular and plural", %{conn: conn, org: org} do
      row = failed(org, 422, 1)
      {:ok, lv, _html} = admin_live(conn, org, "fr")
      assert has_element?(lv, "#index-now-refused", "son URL a été abandonnée")
      {:ok, lv, _html} = admin_live(conn, org, "es")
      assert has_element?(lv, "#index-now-refused", "su URL se descartó")

      failed(org, 422, 2, row)
      {:ok, lv, _html} = admin_live(conn, org, "fr")
      assert has_element?(lv, "#index-now-refused", "ses 2 URL ont été abandonnées")
      {:ok, lv, _html} = admin_live(conn, org, "es")
      assert has_element?(lv, "#index-now-refused", "sus 2 URL se descartaron")
    end
  end

  defp failed(org, status, count, row \\ nil) do
    row =
      row || CMS.save_site_index_now!(%{enabled: true}, authorize?: false, tenant: org.id)

    record(row, org, %{last_outcome: :failed, last_http_status: status, last_url_count: count})
  end

  defp record(row, org, attrs),
    do: CMS.record_index_now_submission!(row, attrs, authorize?: false, tenant: org.id)

  defp dropped(org, count, row \\ nil) do
    row =
      row || CMS.save_site_index_now!(%{enabled: true}, authorize?: false, tenant: org.id)

    CMS.record_index_now_submission!(row, %{last_dropped_count: count},
      authorize?: false,
      tenant: org.id
    )
  end

  defp admin_live(conn, org, locale \\ "en") do
    conn
    |> org_conn(org)
    |> log_in(authed_user(:admin))
    |> Plug.Conn.put_session("locale", locale)
    |> live(~p"/editor/indexnow")
  end

  defp authed_user(role) do
    email = "indexnowlive-#{role}-#{System.unique_integer([:positive])}@example.com"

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
