defmodule KilnCMSWeb.SecurityLogLiveFloorTest do
  @moduledoc """
  The security log page's retention section under an operator minimum above
  the default: a site with no row shows the window it gets and does not call
  the default its own setting.

  `async: false`: it moves the operator's minimum
  (`:security_log_min_retention_days`), an `Application.put_env`.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User

  @moduletag :capture_log
  @password "password1234!"

  setup do
    previous = Application.get_env(:kiln_cms, :security_log_min_retention_days)
    Application.put_env(:kiln_cms, :security_log_min_retention_days, 400)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:kiln_cms, :security_log_min_retention_days, previous),
        else: Application.delete_env(:kiln_cms, :security_log_min_retention_days)
    end)

    org =
      Ash.Seed.seed!(Accounts.Organization, %{
        name: "Floor Site",
        slug: "seclogfloor-#{System.unique_integer([:positive])}",
        status: :active
      })

    %{org: org}
  end

  test "with no row, the page shows the minimum and no below-minimum note", %{
    conn: conn,
    org: org
  } do
    {:ok, lv, html} = admin_conn(conn, org) |> live(~p"/editor/security-log")

    assert html =~ "Events are deleted 400 days after they happen."
    refute has_element?(lv, "#security-log-retention-below-floor")
    assert html =~ "0 keeps them forever; otherwise at least 400 days."
  end

  defp admin_conn(conn, org) do
    email = "seclogfloor-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :editor
    })

    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      user_id: user.id,
      organization_id: org.id,
      role: :admin
    })

    conn
    |> org_conn(org)
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end
end
