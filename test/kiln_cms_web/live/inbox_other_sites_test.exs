defmodule KilnCMSWeb.InboxOtherSitesTest do
  @moduledoc """
  What `/editor/inbox` says about unread notifications on the reader's other
  sites. Who is told is `KilnCMS.Notifications.UnreadOnOtherSitesTest`'s; this
  is the page. Not async: `with_console_host/0` is VM-global.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import KilnCMS.SecondFactorFixtures, only: [with_console_host: 0]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Notifications
  alias KilnCMSWeb.Plugs.ConsoleHost

  @password "password123456"

  setup do
    %{here: site("Clinic A"), there: site("Clinic B"), me: signed_in_user()}
  end

  defp unique, do: System.unique_integer([:positive])

  defp site(name),
    do: Ash.Seed.seed!(Accounts.Organization, %{name: name, slug: "inbox-#{unique()}"})

  defp signed_in_user do
    email = "inbox-sites-#{unique()}@example.com"

    Ash.Seed.seed!(Accounts.User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :viewer
    })

    {:ok, user} =
      Accounts.User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp member!(user, org) do
    Ash.Seed.seed!(Accounts.OrgMembership, %{
      user_id: user.id,
      organization_id: org.id,
      role: :editor
    })
  end

  defp notify(user, org) do
    Notifications.record_notification!(
      %{
        user_id: user.id,
        event: :comment_added,
        content_type: "page",
        content_id: Ecto.UUID.generate(),
        title: "Private draft title"
      },
      tenant: org.id
    )
  end

  defp open(conn, user, host, path \\ "/editor/inbox") do
    {:ok, lv, _html} =
      %{conn | host: host}
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(user)
      |> live(path)

    lv
  end

  describe "with a console host" do
    setup ctx do
      with_console_host()
      member!(ctx.me, ctx.here)
      %{host: ConsoleHost.console_host_for(ctx.here)}
    end

    test "names the site and links to its own console's unread inbox", ctx do
      member!(ctx.me, ctx.there)
      for _ <- 1..3, do: notify(ctx.me, ctx.there)

      lv = open(ctx.conn, ctx.me, ctx.host)
      entry = lv |> element("#inbox-other-site-#{ctx.there.id}") |> render()

      assert entry =~ "3 unread on Clinic B"
      # A count, never a row.
      refute render(lv) =~ "Private draft title"

      [href] = entry |> LazyHTML.from_fragment() |> LazyHTML.attribute("href")
      uri = URI.parse(href)
      assert uri.host == "#{ctx.there.slug}.#{ConsoleHost.console_host()}"
      assert {uri.path, uri.query} == {"/editor/inbox", "filter=unread"}
    end

    test "follows a read made on the other site, and a new row there", ctx do
      member!(ctx.me, ctx.there)
      lv = open(ctx.conn, ctx.me, ctx.host)
      refute has_element?(lv, "#inbox-other-sites")

      # The notifier's own path, which announces the row.
      :ok =
        Notifications.record_in_app(%{
          user_id: ctx.me.id,
          org_id: ctx.there.id,
          event: :comment_added,
          content_type: "page",
          content_id: Ecto.UUID.generate(),
          title: "The intro"
        })

      render(lv)
      assert has_element?(lv, "#inbox-other-sites", "1 unread on Clinic B")

      {:ok, 1} = Notifications.mark_all_read(ctx.me, ctx.there)
      render(lv)
      refute has_element?(lv, "#inbox-other-sites")
    end

    test "no entry for a member of one site, or after the membership is removed", ctx do
      notify(ctx.me, ctx.there)
      refute ctx.conn |> open(ctx.me, ctx.host) |> has_element?("#inbox-other-sites")

      membership = member!(ctx.me, ctx.there)
      lv = open(ctx.conn, ctx.me, ctx.host)
      assert has_element?(lv, "#inbox-other-sites")

      # The row alone, so this page stays signed in and has to re-read: the
      # real removal also ends the account's sessions.
      KilnCMS.Repo.delete!(membership)
      send(lv.pid, :notifications_changed)
      render(lv)
      refute has_element?(lv, "#inbox-other-sites")
    end

    test "the empty unread list doesn't claim you are caught up everywhere", ctx do
      lv = open(ctx.conn, ctx.me, ctx.host, "/editor/inbox?filter=unread")
      assert has_element?(lv, "#inbox-empty", "You are all caught up.")

      member!(ctx.me, ctx.there)
      notify(ctx.me, ctx.there)

      lv = open(ctx.conn, ctx.me, ctx.host, "/editor/inbox?filter=unread")
      assert has_element?(lv, "#inbox-empty", "You are all caught up on this site.")
    end
  end

  test "without a console host the page holds neither the site's name nor its host", ctx do
    member!(ctx.me, ctx.here)
    member!(ctx.me, ctx.there)
    for _ <- 1..3, do: notify(ctx.me, ctx.there)

    lv = open(ctx.conn, ctx.me, "#{ctx.here.slug}.#{KilnCMSWeb.Tenant.base_host()}")
    html = render(lv)

    assert has_element?(lv, "#inbox-other-sites", "on another of your sites")
    refute html =~ "Clinic B"
    refute html =~ ctx.there.slug
    refute html =~ ctx.there.id
    refute html =~ "3 unread"
  end
end
