defmodule KilnCMSWeb.FormRetentionJobOffTest do
  @moduledoc """
  The form builder with the retention job turned off
  (`KILN_FORM_RETENTION_CRON=false`, #3813): nothing is deleted, so the
  Entries tab shows no deletion date and says why, and the General tab's
  "Keep entries" says so too.

  Not async: it changes `:form_retention_cron`, which is VM-global.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  setup do
    previous = Application.get_env(:kiln_cms, :form_retention_cron)
    Application.put_env(:kiln_cms, :form_retention_cron, false)
    on_exit(fn -> Application.put_env(:kiln_cms, :form_retention_cron, previous) end)
  end

  defp authed_admin do
    email = "frjo-#{System.unique_integer([:positive])}@example.com"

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

  defp tab(lv, name),
    do: lv |> element(~s(#form-builder-tabs button[phx-value-tab="#{name}"])) |> render_click()

  test "no deletion dates, and both tabs say the job is off", %{conn: conn} do
    admin = authed_admin()

    form =
      CMS.create_form!(
        %{
          name: "Contact",
          slug: "frjo-#{System.unique_integer([:positive])}",
          retention_days: 30
        },
        actor: admin
      )

    entry =
      CMS.create_form_submission!(%{form_id: form.id, data: %{"message" => "hi"}},
        authorize?: false
      )

    {:ok, lv, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)
      |> live(~p"/editor/forms/#{form.id}")

    tab(lv, "entries")
    assert has_element?(lv, "#entries-retention", "turned off on this server")
    refute render(lv) =~ "Entries are deleted 30 days after they arrive."
    refute has_element?(lv, "#submission-#{entry.id}-deletes")

    tab(lv, "general")
    assert has_element?(lv, "#gf-retention-job-off", "turned off on this server")
  end
end
