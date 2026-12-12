defmodule KilnCMSWeb.TeamPublishingCardTest do
  @moduledoc """
  Team → Publishing card copy (#2474 item 3). Since #2472 the switch decides who
  may take content down as well as who may publish, and the "off" copy says so.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User

  @password "password123456"

  defp authed_admin do
    email = "team-pub-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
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

  defp set_editors_can_publish!(admin, value) do
    {:ok, _} =
      KilnCMS.CMS.EditorialSettings.save(%{editors_can_publish: value},
        actor: admin,
        tenant: KilnCMS.Accounts.default_org_id()
      )
  end

  test "the off copy says an admin publishes and takes content down, and toggling swaps it",
       %{conn: conn} do
    admin = authed_admin()
    set_editors_can_publish!(admin, false)

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    {:ok, view, _html} = live(conn, ~p"/editor/team")

    card = view |> element("#team-publishing") |> render()

    assert card =~
             "Editors submit their work for review, and an admin publishes it or takes it down."

    html = view |> element("#team-toggle-publishing") |> render_click()

    assert html =~ "Editors publish their own work."
    refute html =~ "an admin publishes it or takes it down"
  end
end
