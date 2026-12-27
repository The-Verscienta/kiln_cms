defmodule KilnCMSWeb.RegistrationExpiryJobOffTest do
  @moduledoc """
  The registration settings with the expiry job turned off
  (`KILN_REGISTRATION_EXPIRY_CRON=false`, #2515): nothing is turned away, so
  the page says so beside the setting and does not claim it is on.

  Not async: it changes `:registration_expiry_cron`, which is VM-global.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.Registrations.ExpiryWorker
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "registration-expiry-123"

  setup do
    previous = Application.get_env(:kiln_cms, :registration_expiry_cron)
    Application.put_env(:kiln_cms, :registration_expiry_cron, false)
    on_exit(fn -> Application.put_env(:kiln_cms, :registration_expiry_cron, previous) end)
  end

  defp site_admin(site) do
    email = "rejo-#{System.unique_integer([:positive])}@example.com"

    user =
      Ash.Seed.seed!(User, %{
        email: email,
        hashed_password: Bcrypt.hash_pwd_salt(@password),
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    Ash.Seed.seed!(OrgMembership, %{
      user_id: user.id,
      organization_id: site.id,
      role: :admin,
      status: :active
    })

    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  test "enabled?/0 follows the cron key" do
    refute ExpiryWorker.enabled?()
  end

  test "the page says the job is off and not that the setting is on", %{conn: conn} do
    site = org("regexpiry-off")

    CMS.save_site_registration!(%{expire_unconfirmed_after_days: 14},
      authorize?: false,
      tenant: site.id
    )

    {:ok, lv, _html} =
      conn
      |> org_conn(site)
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(site_admin(site))
      |> live(~p"/editor/registrations")

    assert has_element?(lv, "#registration-expiry-job-off", "turned off on this server")
    refute has_element?(lv, "#registrations-expiry-on")
  end
end
