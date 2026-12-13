defmodule KilnCMSWeb.FormBuilderRetentionTest do
  @moduledoc """
  The form builder's retention settings (#2265): the General tab's "Keep
  entries" choice, labelled with the site default it falls back to, and the
  Entries tab's line saying how long entries are kept and each entry's
  deletion date.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_user(role) do
    email = "fbr-#{System.unique_integer([:positive])}@example.com"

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

  defp org_id, do: KilnCMS.Accounts.default_org_id()

  defp new_form(form_attrs) do
    admin = authed_user(:admin)
    slug = "fbr-#{System.unique_integer([:positive])}"
    form = CMS.create_form!(Map.merge(%{name: "Contact", slug: slug}, form_attrs), actor: admin)
    {form, admin}
  end

  defp open(conn, form, admin) do
    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/forms/#{form.id}")
    lv
  end

  defp tab(lv, name),
    do: lv |> element(~s(#form-builder-tabs button[phx-value-tab="#{name}"])) |> render_click()

  defp stored(form, admin), do: CMS.get_form!(form.id, actor: admin)

  test "saves the form's own retention, keep forever, and the site default back", %{conn: conn} do
    {form, admin} = new_form(%{})
    lv = open(conn, form, admin)
    tab(lv, "general")

    assert has_element?(
             lv,
             ~s(#gf-retention option[value=""][selected]),
             "Site default (Forever)"
           )

    lv |> form("#form-general", form: %{retention_days: "90"}) |> render_submit()
    assert stored(form, admin).retention_days == 90
    assert has_element?(lv, ~s(#gf-retention option[value="90"][selected]))

    lv |> form("#form-general", form: %{retention_days: "0"}) |> render_submit()
    assert stored(form, admin).retention_days == 0

    lv |> form("#form-general", form: %{retention_days: ""}) |> render_submit()
    assert stored(form, admin).retention_days == nil
  end

  test "Keep entries links to its guide (#3813)", %{conn: conn} do
    {form, admin} = new_form(%{})
    lv = open(conn, form, admin)
    tab(lv, "general")

    assert has_element?(
             lv,
             ~s(#gf-retention-docs[href="#{KilnCMSWeb.CoreComponents.docs_url("forms.md#delete-old-entries-automatically")}"])
           )

    refute has_element?(lv, "#gf-retention-job-off")
  end

  test "the site default option says what the default is", %{conn: conn} do
    {form, admin} = new_form(%{})
    CMS.save_form_retention_settings!(%{retention_days: 30}, actor: admin, tenant: org_id())

    lv = open(conn, form, admin)
    tab(lv, "general")

    assert has_element?(lv, ~s(#gf-retention option[value=""]), "Site default (30 days)")
  end

  test "the Entries tab says when each entry is deleted", %{conn: conn} do
    {form, admin} = new_form(%{retention_days: 30})

    entry =
      CMS.create_form_submission!(%{form_id: form.id, data: %{"message" => "hi"}},
        authorize?: false
      )
      |> Ash.Seed.update!(%{inserted_at: ~U[2026-12-01 09:00:00.000000Z]})

    lv = open(conn, form, admin)
    html = tab(lv, "entries")

    assert has_element?(
             lv,
             "#entries-retention",
             "Entries are deleted 30 days after they arrive."
           )

    assert has_element?(lv, "#submission-#{entry.id}-deletes", "Deleted on 2026-12-31")
    assert html =~ "Deleted on 2026-12-31"
  end

  test "the Entries tab follows the site default when the form has none", %{conn: conn} do
    {form, admin} = new_form(%{})
    CMS.save_form_retention_settings!(%{retention_days: 7}, actor: admin, tenant: org_id())

    CMS.create_form_submission!(%{form_id: form.id, data: %{"message" => "hi"}},
      authorize?: false
    )

    lv = open(conn, form, admin)
    tab(lv, "entries")

    assert has_element?(lv, "#entries-retention", "Entries are deleted 7 days after they arrive.")
  end

  test "a form that keeps its entries says so and shows no deletion date", %{conn: conn} do
    {form, admin} = new_form(%{retention_days: 0})
    CMS.save_form_retention_settings!(%{retention_days: 7}, actor: admin, tenant: org_id())

    entry =
      CMS.create_form_submission!(%{form_id: form.id, data: %{"message" => "hi"}},
        authorize?: false
      )

    lv = open(conn, form, admin)
    tab(lv, "entries")

    assert has_element?(lv, "#entries-retention", "Entries are kept until you delete them.")
    refute has_element?(lv, "#submission-#{entry.id}-deletes")
  end
end
