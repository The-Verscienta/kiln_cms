defmodule KilnCMSWeb.AccountRegistrationsHostTest do
  @moduledoc """
  Which registrations `/account` lists on which host. A site's host serves
  that site's injected code, so the page there speaks of that site's
  registration only, on the main host too; a console host, where injected code
  never runs, lists every site's.

  `async: false`: the console host is `Application.put_env`, VM-global.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.SecondFactorFixtures
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.CMS

  @moduletag :capture_log

  setup do
    [here, elsewhere] = for slug <- ["acchosta", "acchostb"], do: named_site(slug)
    %{here: here, elsewhere: elsewhere}
  end

  defp named_site(slug) do
    site = org(slug)
    name = "Site #{slug} #{System.unique_integer([:positive])}"
    CMS.save_site_branding!(%{site_name: name}, authorize?: false, tenant: site.id)
    %{org: site, name: name}
  end

  defp row(user, site, status, attrs \\ %{}) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(
        %{user_id: user.id, organization_id: site.id, role: :viewer, status: status},
        attrs
      )
    )
  end

  # Both renders: the HTML the server sends, and the connected page.
  defp open(conn) do
    dead = conn |> get(~p"/account") |> html_response(200)
    {:ok, lv, _html} = live(conn, ~p"/account")
    {lv, dead <> render(lv)}
  end

  for console? <- [false, true] do
    describe "on a site's host, console host #{if console?, do: "set", else: "unset"}" do
      setup do
        if unquote(console?), do: with_console_host(), else: :ok
      end

      test "lists this site's registration and no other site's", %{
        conn: conn,
        here: here,
        elsewhere: elsewhere
      } do
        for status <- [:pending, :rejected] do
          user = seed_user()
          own = row(user, here.org, :pending)
          other = row(user, elsewhere.org, status)

          {lv, html} = conn |> signed_in(user, here.org) |> open()

          assert has_element?(lv, "#registration-#{own.id}", here.name)
          refute html =~ other.id
          refute html =~ elsewhere.name
        end
      end

      test "says nothing to a member whose only registration is elsewhere", %{
        conn: conn,
        here: here,
        elsewhere: elsewhere
      } do
        # Unconfirmed: the "confirm first" prompt would tell on the other
        # registration as much as its name would.
        user = Ash.Seed.update!(seed_user(), %{confirmed_at: nil})
        row(user, here.org, :active)
        row(user, elsewhere.org, :pending)

        {lv, html} = conn |> signed_in(user, here.org) |> open()

        refute has_element?(lv, "#registration-status")
        refute has_element?(lv, "#confirm-first")
        refute html =~ elsewhere.name
      end

      test "the main host is a site's host too", %{conn: conn, elsewhere: elsewhere} do
        user = seed_user()
        own = row(user, Accounts.default_org(), :pending)
        row(user, elsewhere.org, :rejected)

        {lv, html} =
          conn |> signed_in(user, elsewhere.org) |> main_host_conn() |> open()

        assert has_element?(lv, "#registration-#{own.id}")
        refute html =~ elsewhere.name
      end
    end
  end

  test "the event cannot re-queue, or tell of, the user's own registration elsewhere", %{
    conn: conn,
    here: here,
    elsewhere: elsewhere
  } do
    user = seed_user()
    row(user, here.org, :active)
    other = row(user, elsewhere.org, :rejected, %{expired_at: DateTime.utc_now()})

    {lv, _html} = conn |> signed_in(user, here.org) |> open()

    replies =
      for id <- [other.id, Ash.UUID.generate()] do
        html = render_click(lv, "requeue_registration", %{"id" => id})
        assert html =~ "That registration can&#39;t go back on the waiting list."
        refute html =~ elsewhere.name
        html
      end

    # The same answer for a real registration elsewhere and for no row at all.
    assert [same, same] = replies

    assert %{status: :rejected} =
             Accounts.get_org_membership!(user.id, elsewhere.org.id, authorize?: false)
  end

  test "the resend event does not tell of a registration elsewhere", %{
    conn: conn,
    here: here,
    elsewhere: elsewhere
  } do
    user = Ash.Seed.update!(seed_user(), %{confirmed_at: nil})
    own = row(user, here.org, :pending)
    row(user, elsewhere.org, :pending)

    {lv, _html} = conn |> signed_in(user, here.org) |> open()
    assert has_element?(lv, "#resend-confirmation")

    # This site's is decided after the page loaded; the other still waits.
    Ash.Seed.update!(own, %{status: :rejected})
    html = render_click(lv, "resend_confirmation", %{})

    refute html =~ "sent a new confirmation link"
    refute has_element?(lv, "#resend-confirmation")
  end

  describe "on a console host" do
    setup do
      with_console_host()
    end

    test "lists every site's registration, and re-queues an expired one", %{
      conn: conn,
      here: here,
      elsewhere: elsewhere
    } do
      user = seed_user()
      own = row(user, here.org, :pending)
      other = row(user, elsewhere.org, :rejected, %{expired_at: DateTime.utc_now()})

      {lv, _html} = conn |> signed_in(user, here.org) |> console_conn(here.org) |> open()

      assert has_element?(lv, "#registration-#{own.id}", here.name)
      assert has_element?(lv, "#registration-#{other.id}", elsewhere.name)

      lv |> element("#requeue-registration-#{other.id}") |> render_click()

      assert has_element?(
               lv,
               "#registration-#{other.id}",
               "Waiting for approval on #{elsewhere.name}"
             )

      # Said of that site, not of the host it is read on (#2515).
      assert has_element?(lv, "#registration-#{other.id}", "what's public on that site")
    end

    # The page's signed session is in its HTML and carries the sign-in, so
    # injected code can send it off to be joined on the console host itself.
    test "a site page's session joined on the console host lists only the site's", %{
      conn: conn,
      here: here,
      elsewhere: elsewhere
    } do
      user = seed_user()
      row(user, here.org, :pending)
      other = row(user, elsewhere.org, :rejected, %{expired_at: DateTime.utc_now()})

      page = conn |> signed_in(user, here.org) |> get(~p"/account")
      console = console_conn(page, here.org).host

      {:ok, lv, _html} =
        page
        |> put_private(:live_view_connect_info, %{uri: URI.parse("http://#{console}/live")})
        |> Map.put(:host, console)
        |> live()

      html = render(lv)
      assert html =~ here.name
      refute html =~ elsewhere.name

      render_click(lv, "requeue_registration", %{"id" => other.id})

      assert %{status: :rejected} =
               Accounts.get_org_membership!(user.id, elsewhere.org.id, authorize?: false)
    end

    # Injected code writes the join payload itself, so it can claim the page
    # is the console's. The host that counts is the connection's.
    test "a socket on a site's host cannot claim the console host", %{
      conn: conn,
      here: here,
      elsewhere: elsewhere
    } do
      user = seed_user()
      row(user, here.org, :pending)
      row(user, elsewhere.org, :rejected)

      page = conn |> signed_in(user, here.org) |> get(~p"/account")
      console = console_conn(page, here.org).host

      {:ok, lv, _html} =
        page
        |> put_private(:live_view_connect_info, %{uri: URI.parse("http://#{page.host}/live")})
        |> Map.put(:host, console)
        |> live()

      html = render(lv)
      assert html =~ here.name
      refute html =~ elsewhere.name
    end
  end
end
