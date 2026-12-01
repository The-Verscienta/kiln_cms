defmodule KilnCMSWeb.FormRedirectLiveTest do
  @moduledoc """
  A form's redirect in the console (#2264): the builder's Confirmations tab,
  the site's list on `/editor/forms/settings`, and duplicating a form that has
  one. Each section saves only what it shows, a refused value stays on screen
  with the reason, and a list that can't be read is never shown as an empty one.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.Test.FailingReads
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMSWeb.FormRedirectMessages

  @moduletag :capture_log

  @password "password1234!"
  @settings "/editor/forms/settings"

  setup %{conn: conn} do
    org = org("formredirect")
    user = authed_user()

    membership =
      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: user.id,
        organization_id: org.id,
        role: :admin
      })

    %{
      org: org,
      user: user,
      membership: membership,
      opts: [actor: user, tenant: org],
      conn: conn |> org_conn(org) |> log_in(user)
    }
  end

  defp form!(attrs, opts) do
    CMS.create_form!(
      Map.merge(%{name: "Contact", slug: "frl-#{System.unique_integer([:positive])}"}, attrs),
      opts
    )
  end

  defp allow!(origins, opts),
    do: CMS.save_site_form_redirects!(%{redirect_origins: origins}, opts)

  defp origins(opts) do
    case CMS.list_site_form_redirects!(opts) do
      [] -> :none
      [row] -> row.redirect_origins
    end
  end

  defp confirmations(conn, form) do
    {:ok, lv, _html} = live(conn, "/editor/forms/#{form.id}")
    lv |> element(~s(#form-builder-tabs button[phx-value-tab="confirmations"])) |> render_click()
    lv
  end

  defp save(lv, attrs),
    do: lv |> form("#form-confirmations", form: attrs) |> render_submit()

  describe "the Confirmations tab" do
    test "saves a path, and clears it", %{conn: conn, opts: opts} do
      form = form!(%{}, opts)
      lv = confirmations(conn, form)

      assert has_element?(lv, ~s(label[for="cf-redirect"]), "Redirect")
      assert has_element?(lv, ~s(#cf-redirect[aria-describedby="cf-redirect-help"]))
      assert save(lv, %{redirect_url: "/thanks"}) =~ "Saved."
      assert CMS.get_form!(form.id, opts).redirect_url == "/thanks"
      assert has_element?(lv, ~s(#cf-redirect[value="/thanks"]))
      refute has_element?(lv, "#cf-redirect-away")

      assert save(lv, %{redirect_url: ""}) =~ "Saved."
      assert CMS.get_form!(form.id, opts).redirect_url == nil
    end

    test "warns when the redirect leaves the site", %{conn: conn, opts: opts} do
      allow!(["https://partner.example"], opts)
      lv = confirmations(conn, form!(%{}, opts))
      save(lv, %{redirect_url: "https://partner.example/x"})

      assert has_element?(lv, "#cf-redirect-away", "leaves this site")
      refute has_element?(lv, "#cf-redirect-unused")
    end

    test "says when the saved redirect isn't being used, until it's changed", %{
      conn: conn,
      opts: opts
    } do
      allow!(["https://partner.example"], opts)
      form = form!(%{redirect_url: "https://partner.example/x"}, opts)
      allow!([], opts)

      lv = confirmations(conn, form)
      assert has_element?(lv, "#cf-redirect-unused", "isn't being used")
      refute has_element?(lv, "#cf-redirect-away")

      save(lv, %{redirect_url: "/thanks"})
      refute has_element?(lv, "#cf-redirect-unused")
    end

    # Seeded: here a site's own address is plain HTTP, which only the default
    # site's `localhost` may be. It passes only with the right organization.
    test "a full address on this site isn't called another site, or unused" do
      org = Accounts.default_org()
      user = authed_user()

      Ash.Seed.seed!(
        Accounts.OrgMembership,
        %{user_id: user.id, organization_id: org.id, role: :admin}
      )

      own = KilnCMSWeb.Tenant.base_url(org)

      form =
        Ash.Seed.seed!(CMS.Form, %{
          name: "Contact",
          slug: "frl-own-#{System.unique_integer([:positive])}",
          org_id: org.id,
          redirect_url: own <> "/thanks"
        })

      lv = build_conn() |> log_in(user) |> confirmations(form)
      assert has_element?(lv, ~s(#cf-redirect[value="#{own}/thanks"]))
      refute has_element?(lv, "#cf-redirect-away")
      refute has_element?(lv, "#cf-redirect-unused")
      assert has_element?(lv, "#cf-redirect-help", own)
    end

    test "links to the list, and explains what can go wrong", %{conn: conn, opts: opts} do
      lv = confirmations(conn, form!(%{}, opts))

      assert has_element?(lv, ~s(#cf-redirect-help a[href="#{@settings}"]))
      help = lv |> element("#cf-redirect-help") |> render()
      assert help =~ "language"
      assert help =~ "embed"
      assert help =~ "success message"
    end

    test "a refused value stays, with everything else typed, and the reason", %{
      conn: conn,
      opts: opts
    } do
      form = form!(%{success_message: "Before"}, opts)
      lv = confirmations(conn, form)

      html =
        save(lv, %{
          redirect_url: "https://unlisted.example/x",
          success_message: "After",
          autoresponder_subject: "Typed subject",
          autoresponder_body: "Typed body",
          autoresponder_enabled: "true"
        })

      assert html =~ escaped(FormRedirectMessages.redirect(:origin_not_allowed))
      assert has_element?(lv, ~s(#cf-redirect[value="https://unlisted.example/x"]))
      assert has_element?(lv, ~s(#cf-redirect[aria-invalid="true"]))

      assert has_element?(
               lv,
               ~s(#cf-redirect[aria-describedby="cf-redirect-help cf-redirect-error"])
             )

      assert has_element?(
               lv,
               "#cf-redirect-error",
               FormRedirectMessages.redirect(:origin_not_allowed)
             )

      assert has_element?(lv, ~s(#cf-success[value="After"]))
      assert has_element?(lv, ~s(#cf-ar-subject[value="Typed subject"]))
      assert lv |> element("#cf-ar-body") |> render() =~ "Typed body"
      assert has_element?(lv, ~s(input[name="form[autoresponder_enabled]"][checked]))

      stored = CMS.get_form!(form.id, opts)
      assert {stored.success_message, stored.redirect_url} == {"Before", nil}
      refute stored.autoresponder_enabled

      # Fixing it clears the error.
      save(lv, %{redirect_url: "/thanks", autoresponder_enabled: "false"})
      refute has_element?(lv, "#cf-redirect-error")
      refute has_element?(lv, "#cf-redirect[aria-invalid]")
      assert CMS.get_form!(form.id, opts).success_message == "After"
    end

    test "a refused value stays when another tab is saved", %{conn: conn, opts: opts} do
      form = form!(%{success_message: "Before"}, opts)
      lv = confirmations(conn, form)
      save(lv, %{redirect_url: "https://unlisted.example/x", success_message: "After"})

      tab = fn name ->
        lv
        |> element(~s(#form-builder-tabs button[phx-value-tab="#{name}"]))
        |> render_click()
      end

      tab.("general")

      assert lv
             |> form("form[phx-submit=save_form]", form: %{name: "Renamed"})
             |> render_submit() =~ "Saved."

      tab.("confirmations")
      assert has_element?(lv, ~s(#cf-redirect[value="https://unlisted.example/x"]))
      assert has_element?(lv, ~s(#cf-success[value="After"]))
      assert has_element?(lv, "#cf-redirect-error")

      stored = CMS.get_form!(form.id, opts)
      assert {stored.name, stored.success_message} == {"Renamed", "Before"}
      assert stored.redirect_url == nil
    end

    test "the other tabs leave the redirect alone, and it leaves them alone", %{
      conn: conn,
      opts: opts
    } do
      allow!(["https://partner.example"], opts)

      form =
        form!(
          %{
            redirect_url: "https://partner.example/x",
            notify_email: "team@example.com",
            embed_origins: ["https://embedder.example"]
          },
          opts
        )

      # Removed since: no tab may trip over that, or drop the redirect.
      allow!([], opts)
      {:ok, lv, _html} = live(conn, "/editor/forms/#{form.id}")

      tab = fn name ->
        lv
        |> element(~s(#form-builder-tabs button[phx-value-tab="#{name}"]))
        |> render_click()
      end

      tab.("general")
      lv |> form("form[phx-submit=save_form]", form: %{name: "Renamed"}) |> render_submit()
      tab.("notifications")

      lv
      |> form("form[phx-submit=save_form]", form: %{notify_email: "new@example.com"})
      |> render_submit()

      tab.("embed")

      lv
      |> form("form[phx-submit=save_form]", form: %{embed_mode: "closed", embed_origins: ""})
      |> render_submit()

      tab.("confirmations")
      assert save(lv, %{success_message: "New message"}) =~ "Saved."

      stored = CMS.get_form!(form.id, opts)
      assert stored.redirect_url == "https://partner.example/x"
      assert stored.name == "Renamed"
      assert stored.notify_email == "new@example.com"
      assert stored.embed_origins == []
      assert stored.success_message == "New message"
    end

    test "a page opened earlier doesn't put an old redirect back", %{conn: conn, opts: opts} do
      form = form!(%{redirect_url: "/old"}, opts)
      lv = confirmations(conn, form)
      CMS.update_form!(form, %{redirect_url: "/new"}, opts)

      save(lv, %{success_message: "Hello"})
      assert CMS.get_form!(form.id, opts).redirect_url == "/new"
    end
  end

  describe "the site's list" do
    test "saves exact sites in one form, and shows them", %{conn: conn, opts: opts} do
      {:ok, lv, _html} = live(conn, @settings)
      assert has_element?(lv, ~s(label[for="redirect-origins"]))

      assert save_list(lv, "HTTPS://A.example:443\nhttps://b.example:8443") =~
               "Redirect sites saved."

      assert origins(opts) == ["https://a.example", "https://b.example:8443"]

      assert lv |> element("#redirect-origins") |> render() =~
               "https://a.example\nhttps://b.example:8443"

      assert save_list(lv, "") =~ "Redirect sites saved."
      assert origins(opts) == []
    end

    test "explains what it allows", %{conn: conn} do
      {:ok, lv, _html} = live(conn, @settings)
      help = lv |> element("#redirect-origins-help") |> render()

      assert help =~ "16"
      assert help =~ "wildcard"
      assert help =~ escaped("this site's main address are always allowed")
      assert help =~ escaped("this site's other addresses in full, list them")
      assert lv |> element("#form-redirects") |> render() =~ "its own redirects"
    end

    test "a refused list stays on screen, with the entry named", %{conn: conn, opts: opts} do
      allow!(["https://a.example"], opts)
      {:ok, lv, _html} = live(conn, @settings)

      for {typed, entry, reason} <- [
            {"https://ok.example\nhttps://*.b.example", "https://*.b.example", :invalid},
            {"https://ok.example/path", "https://ok.example/path", :invalid},
            {"https://ok.example\nhttps://OK.example", "https://ok.example", :duplicate}
          ] do
        html = save_list(lv, typed)
        message = FormRedirectMessages.origin(reason, entry)
        assert html =~ escaped(message)
        assert lv |> element("#redirect-origins") |> render() =~ typed
        assert has_element?(lv, ~s(#redirect-origins[aria-invalid="true"]))
        assert has_element?(lv, "#redirect-origins-error", message)
        assert origins(opts) == ["https://a.example"]
      end

      # Too many: the limit's own message.
      too_many = Enum.map_join(1..17, "\n", &"https://s#{&1}.example")
      save_list(lv, too_many)
      assert has_element?(lv, "#redirect-origins-error", "16")
      assert origins(opts) == ["https://a.example"]
    end

    test "the three sections save only themselves", %{conn: conn, opts: opts} do
      CMS.save_site_embed_settings!(%{embed_origins: ["https://embed.example"]}, opts)
      CMS.save_form_spam_settings!(%{keywords: ["casino"]}, opts)
      allow!(["https://a.example"], opts)
      {:ok, lv, _html} = live(conn, @settings)

      save_list(lv, "https://b.example")

      lv
      |> form("#embed-default-form", embed: %{mode: "closed", origins: ""})
      |> render_submit()

      lv |> form("#spam-keywords-form", spam: %{keywords: "pills"}) |> render_submit()

      assert origins(opts) == ["https://b.example"]
      assert [%{embed_origins: []}] = CMS.list_site_embed_settings!(opts)
      assert [%{keywords: ["pills"]}] = CMS.list_form_spam_settings!(opts)
    end

    test "a payload with no list changes nothing", %{conn: conn, opts: opts} do
      allow!(["https://a.example"], opts)
      {:ok, lv, _html} = live(conn, @settings)

      for payload <- [
            %{},
            %{"redirects" => "x"},
            %{"redirects" => %{}},
            %{"redirects" => %{"origins" => ["https://b.example"]}}
          ] do
        assert render_submit(lv, "save_redirects", payload) =~ "Something went wrong."
        assert origins(opts) == ["https://a.example"]
      end
    end

    # A refused read answers "no row" unless it asks for an error, and a page
    # that shows "no row" as an empty box erases the list on the next save.
    test "a list that can't be read isn't shown as empty, or saved over", %{
      conn: conn,
      opts: opts,
      membership: membership
    } do
      allow!(["https://a.example"], opts)
      {:ok, lv, _html} = live(conn, @settings)
      assert has_element?(lv, "#form-redirects-form")

      # An admin for everything except these reads, which are refused.
      refusing = fn fun ->
        around_reads(
          :site_form_redirects,
          fn -> set_role(membership, "viewer") end,
          fn -> set_role(membership, "admin") end,
          fun
        )
      end

      # Another section's save reloads all the page's settings.
      save_keywords = fn ->
        lv |> form("#spam-keywords-form", spam: %{keywords: "x"}) |> render_submit()
      end

      assert refusing.(save_keywords) =~ "Spam keywords saved."
      refute has_element?(lv, "#form-redirects-form")
      assert has_element?(lv, ~s(#form-redirects-unavailable[role="alert"]))

      # Readable again by now, but this page was drawn without it.
      for raw <- ["", "https://b.example"] do
        render_submit(lv, "save_redirects", %{"redirects" => %{"origins" => raw}})
        assert origins(opts) == ["https://a.example"]
      end

      save_keywords.()
      assert lv |> element("#redirect-origins") |> render() =~ "https://a.example"

      assert {:ok, _lv, html} = refusing.(fn -> live(conn, @settings) end)

      assert html =~ "form-redirects-unavailable"
      refute html =~ "form-redirects-form"
    end

    test "someone who has stopped being an admin can't save it", %{
      conn: conn,
      opts: opts,
      org: org,
      membership: membership
    } do
      allow!(["https://a.example"], opts)
      {:ok, lv, _html} = live(conn, @settings)

      set_role(membership, "editor")

      render_submit(lv, "save_redirects", %{"redirects" => %{"origins" => ""}})

      assert [%{redirect_origins: ["https://a.example"]}] =
               CMS.list_site_form_redirects!(authorize?: false, tenant: org.id)
    end
  end

  describe "duplicating a form" do
    test "copies its redirect", %{conn: conn, opts: opts} do
      allow!(["https://partner.example"], opts)
      form = form!(%{redirect_url: "https://partner.example/x"}, opts)
      {:ok, lv, _html} = live(conn, "/editor/forms")

      assert duplicate(lv, form) =~ "Form duplicated"
      assert [copy] = copies(form, opts)
      assert copy.redirect_url == "https://partner.example/x"
    end

    test "names the redirect when it can't be copied, and creates nothing", %{
      conn: conn,
      opts: opts
    } do
      allow!(["https://partner.example"], opts)
      form = form!(%{redirect_url: "https://partner.example/x"}, opts)
      allow!([], opts)
      {:ok, lv, _html} = live(conn, "/editor/forms")

      html = duplicate(lv, form)
      assert html =~ "nothing was created"
      assert html =~ "redirect"
      assert html =~ escaped(FormRedirectMessages.redirect(:origin_not_allowed))
      assert copies(form, opts) == []
      assert CMS.get_form!(form.id, opts).redirect_url == "https://partner.example/x"
    end
  end

  test "every reason has its own message, in each language" do
    messages = fn ->
      redirect =
        for reason <- [
              :invalid,
              :https_required,
              :own_form,
              :origin_not_allowed,
              :origins_unavailable
            ],
            do: FormRedirectMessages.redirect(reason)

      redirect ++
        [FormRedirectMessages.origin(:invalid, "x"), FormRedirectMessages.origin(:duplicate, "x")]
    end

    by_locale =
      for locale <- ~w(en es fr) do
        Gettext.with_locale(KilnCMSWeb.Gettext, locale, messages)
      end

    for list <- by_locale, do: assert(length(Enum.uniq(list)) == 7)
    assert by_locale |> Enum.concat() |> Enum.uniq() |> length() == 21
  end

  defp escaped(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  defp set_role(membership, role) do
    KilnCMS.Repo.query!("UPDATE org_memberships SET role = $1 WHERE id = $2", [
      role,
      Ecto.UUID.dump!(membership.id)
    ])
  end

  defp save_list(lv, text) do
    lv
    |> form("#form-redirects-form", redirects: %{origins: text})
    |> render_submit()
  end

  defp duplicate(lv, form) do
    lv
    |> element(~s(button[phx-click="duplicate_form"][phx-value-id="#{form.id}"]))
    |> render_click()
  end

  defp copies(form, opts),
    do: CMS.list_forms!(opts ++ [query: [filter: [slug: "#{form.slug}-copy"]]])

  defp authed_user do
    email = "formredirect-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :editor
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
