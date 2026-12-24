defmodule KilnCMSWeb.FormBuilderNotifyContentsTest do
  @moduledoc """
  The form builder's "What the email contains" setting, and the `?tab=entries`
  address the mail without answers links to (#3826).

  Not async: the default's label follows `KILN_CRYPTO_PROFILE`, which is
  application config.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Crypto.TLS
  alias KilnCMS.Forms

  @password "password123456"

  setup %{conn: conn} do
    email = "fbnc-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    {:ok, admin} =
      User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    form =
      CMS.create_form!(
        %{name: "Contact", slug: "fbnc-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    %{conn: conn, admin: admin, form: form}
  end

  defp tab(lv, name),
    do: lv |> element(~s(#form-builder-tabs button[phx-value-tab="#{name}"])) |> render_click()

  defp open(conn, form, query \\ ""), do: live(conn, "/editor/forms/#{form.id}#{query}")

  defp submission!(form) do
    CMS.create_form_submission!(%{form_id: form.id, data: %{"message" => "secret-answer"}},
      actor: Forms.system(),
      tenant: form.org_id
    )
  end

  describe "the setting" do
    test "is saved from the Notifications tab", %{conn: conn, form: form} do
      {:ok, lv, _html} = open(conn, form)
      tab(lv, "notifications")
      assert has_element?(lv, ~s(#nf-contents option[value="default"][selected]))

      lv
      |> form("#form-notifications",
        form: %{notify_email: "team@example.com", notify_contents: "omit"}
      )
      |> render_submit()

      assert %{notify_contents: :omit, notify_email: "team@example.com"} =
               CMS.get_form!(form.id, authorize?: false)

      assert has_element?(lv, ~s(#nf-contents option[value="omit"][selected]))
    end

    test "a save refuses it when another admin changed it first", %{conn: conn, form: form} do
      {:ok, lv, _html} = open(conn, form)
      tab(lv, "notifications")
      CMS.update_form!(form, %{notify_contents: :omit}, authorize?: false)

      html =
        lv
        |> form("#form-notifications", form: %{notify_contents: "include"})
        |> render_submit()

      assert html =~ "Another admin changed “What the email contains”"
      assert CMS.get_form!(form.id, authorize?: false).notify_contents == :omit
    end

    test "says what the default is on this installation", %{conn: conn, form: form} do
      {:ok, lv, _html} = open(conn, form)

      assert tab(lv, "notifications") =~ "default (the submitted answers)"

      before = Application.get_env(:kiln_cms, TLS)
      Application.put_env(:kiln_cms, TLS, profile: :pq_required)

      on_exit(fn ->
        if before,
          do: Application.put_env(:kiln_cms, TLS, before),
          else: Application.delete_env(:kiln_cms, TLS)
      end)

      {:ok, lv, _html} = open(conn, form)
      assert tab(lv, "notifications") =~ "default (only a link to the form&#39;s entries)"
    end

    test "warns when the confirmation mail still copies answers", %{
      conn: conn,
      admin: admin,
      form: form
    } do
      {:ok, lv, _html} = open(conn, form)
      tab(lv, "notifications")
      refute has_element?(lv, "#nf-contents-autoresponder")

      CMS.create_form_field!(
        %{form_id: form.id, name: "email", label: "Email", field_type: :email, position: 0},
        actor: admin
      )

      CMS.update_form!(
        CMS.get_form!(form.id, authorize?: false),
        %{
          autoresponder_enabled: true,
          autoresponder_subject: "Thanks",
          autoresponder_body: "You wrote [field:email]"
        },
        actor: admin
      )

      {:ok, lv, _html} = open(conn, form)
      tab(lv, "notifications")

      # Nothing to warn about while the notification holds the answers too.
      refute has_element?(lv, "#nf-contents-autoresponder")

      lv
      |> form("#form-notifications", form: %{notify_contents: "omit"})
      |> render_change(%{"_target" => ["form", "notify_contents"]})

      assert has_element?(lv, "#nf-contents-autoresponder")
    end
  end

  describe "?tab=entries" do
    test "opens the entries, and only once connected", %{conn: conn, form: form} do
      submission!(form)

      page = conn |> get("/editor/forms/#{form.id}?tab=entries") |> html_response(200)
      refute page =~ "secret-answer"
      refute page =~ "form-submissions-empty"
      assert page =~ "form-submissions-loading"

      {:ok, lv, html} = open(conn, form, "?tab=entries")
      assert html =~ "secret-answer"
      refute has_element?(lv, "#form-submissions-loading")
      assert has_element?(lv, ~s(#form-builder-tab-entries[aria-selected="true"]))
    end

    test "a tab that doesn't exist opens Fields", %{conn: conn, form: form} do
      for query <- ["?tab=nope", "?tab[]=entries", "?tab[a]=entries"] do
        {:ok, lv, _html} = open(conn, form, query)
        assert has_element?(lv, ~s(#form-builder-tab-fields[aria-selected="true"]))
      end
    end
  end
end
