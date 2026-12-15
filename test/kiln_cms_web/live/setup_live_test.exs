defmodule KilnCMSWeb.SetupLiveTest do
  @moduledoc """
  The first-run setup wizard (#1317): renders only while no admin exists,
  creates exactly one confirmed admin through the policy-gated
  `:bootstrap_admin` action, and applies the optional branding as that admin.

  `async: false` — the happy path writes branding, which busts the shared
  Cachex.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.BreachedPasswordFixtures
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Bootstrap
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  describe "the gate" do
    test "renders while no admin exists", %{conn: conn} do
      {:ok, _lv, html} = live(conn, ~p"/setup")

      assert html =~ "Set up your site"
      assert html =~ "Create your admin account"
    end

    test "both admin password boxes have a show/hide toggle (#1806)", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")

      for id <- ["setup-admin-password", "setup-admin-password-confirmation"] do
        assert has_element?(lv, ~s(#setup-admin-form input[type=password]##{id}))

        assert has_element?(
                 lv,
                 ~s(button##{id}-reveal[type=button][aria-controls="#{id}"][aria-pressed=false][aria-label="Show password"])
               )
      end
    end

    test "opens on the same brand row as the sign-in pages (#1681)", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")

      # Before an admin exists nothing has been branded, so this is the stock
      # identity — the one a fresh install's sign-in page shows too.
      brand = KilnCMS.Branding.defaults()

      # The stock mark is served as its right-sized variants (#2165), so the
      # <img> is the small fallback, not `brand.logo_url` itself.
      assert has_element?(
               lv,
               "header a.auth-brand[href='/'] picture img[src$='/logo-mark-sm.png']"
             )

      assert lv |> element("header a.auth-brand") |> render() =~ brand.site_name
    end

    test "redirects home once an admin exists", %{conn: conn} do
      seed_user(:admin)

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/setup")
    end

    test "a non-admin account does not close the gate", %{conn: conn} do
      # The condition is "no ADMIN", not "no users": an instance with stray
      # viewer accounts (an aborted earlier life) still has nobody who could
      # promote one.
      seed_user(:viewer)

      {:ok, _lv, html} = live(conn, ~p"/setup")

      assert html =~ "Set up your site"
    end

    test "the action itself is forbidden once an admin exists — not just the page" do
      seed_user(:admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               User
               |> Ash.Changeset.for_create(:bootstrap_admin, %{
                 email: "second@example.com",
                 password: "password1234!",
                 password_confirmation: "password1234!"
               })
               |> Ash.create()
    end

    test "the locked re-check refuses a caller that raced past the policy" do
      # `Bootstrap.create_first_admin/1` re-reads under the advisory lock, so
      # even a caller who authorized before the winner committed gets refused.
      seed_user(:admin)

      assert {:error, :already_bootstrapped} =
               Bootstrap.create_first_admin(%{
                 email: "second@example.com",
                 password: "password1234!",
                 password_confirmation: "password1234!"
               })
    end
  end

  # Postgres can't store U+0000 or invalid UTF-8. The action refuses either on
  # its field, rather than the insert answering with the database's own text.
  describe "a value with U+0000 or invalid UTF-8 in it" do
    test "the action refuses it on the email or name field, and creates nothing" do
      for {field, value} <- [
            {:email, "nul\u0000@example.com"},
            {:email, <<"ff", 0xFF, "@example.com">>},
            {:name, "Site\u0000Owner"},
            {:name, <<"Site", 0xFF>>}
          ] do
        attrs =
          Map.merge(
            %{
              email: "nul-owner@example.com",
              name: "Site Owner",
              password: "a-strong-password",
              password_confirmation: "a-strong-password"
            },
            %{field => value}
          )

        assert {:error, error} = Bootstrap.create_first_admin(attrs)

        assert [%Ash.Error.Changes.InvalidAttribute{field: ^field}] =
                 Ash.Error.to_error_class(error).errors
      end

      refute Bootstrap.bootstrapped?()
    end

    test "Finish shows the field's error on step one", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")

      lv
      |> form("#setup-admin-form",
        admin: %{
          email: "owner@example.com",
          name: "Site\u0000Owner",
          password: "a-strong-password",
          password_confirmation: "a-strong-password"
        }
      )
      |> render_submit()

      lv |> form("#setup-site-form", site: %{}) |> render_submit()
      html = lv |> element("button[phx-click=finish]") |> render_click()

      # The field's label, without Ash's "Invalid value provided for name:"
      # (#3859).
      assert html =~ "Display name: is invalid."
      refute html =~ "byte sequence"
      refute Bootstrap.bootstrapped?()
    end

    defp to_site_step(conn) do
      {:ok, lv, _html} = live(conn, ~p"/setup")

      lv
      |> form("#setup-admin-form",
        admin: %{
          email: "owner@example.com",
          password: "a-strong-password",
          password_confirmation: "a-strong-password"
        }
      )
      |> render_submit()

      lv
    end

    defp site_name_errors(html) do
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#setup-site-name-error")
      |> LazyHTML.text()
      |> String.trim()
    end

    test "a site name with U+0000 in it is refused on step two", %{conn: conn} do
      lv = to_site_step(conn)

      html =
        lv |> form("#setup-site-form", site: %{site_name: "Owner\u0000Site"}) |> render_submit()

      assert site_name_errors(html) == "is invalid"
      refute has_element?(lv, "button[phx-click=finish]")
    end

    test "Finish checks the site name again, and creates nothing", %{conn: conn} do
      lv = to_site_step(conn)
      lv |> form("#setup-site-form", site: %{site_name: "Owner's Site"}) |> render_submit()

      # A change event can still arrive after Continue; Finish must not trust
      # what step two checked.
      render_hook(lv, "validate_site", %{"site" => %{"site_name" => <<"Owner", 0xFF>>}})
      html = lv |> element("button[phx-click=finish]") |> render_click()

      assert site_name_errors(html) == "is invalid"
      refute Bootstrap.bootstrapped?()
    end
  end

  describe "landmarks (#2390)" do
    # The dead render, structurally: one h1, the brand row in a `<header>`
    # outside `<main>`, and `main#main` for the skip link. Not an axe run.
    test "one h1, one header with the brand row, one main#main", %{conn: conn} do
      doc = conn |> get(~p"/setup") |> html_response(200) |> LazyHTML.from_document()
      count = fn selector -> doc |> LazyHTML.query(selector) |> Enum.count() end

      assert count.("h1") == 1
      assert doc |> LazyHTML.query("h1") |> LazyHTML.text() |> String.trim() == "Set up your site"
      assert count.("header") == 1
      assert count.("header a.auth-brand") == 1
      assert count.("main") == 1
      assert count.("main#main") == 1
      assert count.("main header") == 0
      assert count.("main a.auth-brand") == 0
      assert count.("a[href='#main']") == 1
    end
  end

  describe "a breached password (#2240)" do
    defp finish_with(conn, password) do
      {:ok, lv, _html} = live(conn, ~p"/setup")

      lv
      |> form("#setup-admin-form",
        admin: %{
          email: "breach-owner@example.com",
          password: password,
          password_confirmation: password
        }
      )
      |> render_submit()

      lv |> form("#setup-site-form", site: %{}) |> render_submit()
      lv |> element("button[phx-click=finish]") |> render_click()
      lv
    end

    test "is allowed, with the warning carried to sign-in", %{conn: conn} do
      pw = password()
      enable!(&ok(&1, breached_body(pw, 12)))

      lv = finish_with(conn, pw)
      flash = assert_redirect(lv, ~p"/sign-in")

      assert flash["error"] == KilnCMS.Accounts.PasswordNotice.message()
      assert flash["info"] =~ "Your site is ready"

      assert {:ok, %User{role: :admin}} =
               Accounts.get_user_by_email("breach-owner@example.com", authorize?: false)
    end

    test "a clean password carries no warning", %{conn: conn} do
      pw = password()
      enable!(&ok(&1, clean_body(pw)))

      lv = finish_with(conn, pw)
      flash = assert_redirect(lv, ~p"/sign-in")

      refute Map.has_key?(flash, "error")
    end
  end

  describe "the walk" do
    test "creates a confirmed admin and the branding, then sends them to sign-in", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")

      lv
      |> form("#setup-admin-form",
        admin: %{
          email: "owner@example.com",
          name: "Site Owner",
          password: "a-strong-password",
          password_confirmation: "a-strong-password"
        }
      )
      |> render_submit()

      lv
      |> form("#setup-site-form",
        site: %{site_name: "Owner's Site", brand_color: "#1d4ed8", theme: "editorial"}
      )
      |> render_submit()

      assert lv |> element("button[phx-click=finish]") |> render_click()
      assert_redirect(lv, ~p"/sign-in")

      {:ok, user} = Accounts.get_user_by_email("owner@example.com", authorize?: false)
      assert user.role == :admin
      assert user.name == "Site Owner"

      # Confirmed at create (auto_confirm_actions): sign-in must not wait on a
      # confirmation mail the instance cannot send yet.
      confirmed = Ash.load!(user, [:confirmed_at], authorize?: false)
      assert confirmed.confirmed_at

      assert {:ok, [row]} = CMS.list_site_branding(tenant: nil, authorize?: false)
      assert row.site_name == "Owner's Site"
      assert row.brand_color == "#1d4ed8"
      assert row.theme == :editorial

      # Something to write on first sign-in: a DRAFT Home page — never
      # published on the operator's behalf — headed with the new site's name.
      assert [home] =
               CMS.list_pages!(
                 query: [filter: [slug: "home"]],
                 authorize?: false,
                 tenant: Accounts.default_org_id()
               )

      assert home.state == :draft
      assert home.title == "Home"
      assert [heading, rich_text] = home.blocks
      assert heading.type == :heading
      assert heading.value.text == "Owner's Site"
      assert rich_text.type == :rich_text

      # "Who can publish?" was left on its default: editors publish.
      assert KilnCMS.CMS.EditorialSettings.editors_can_publish?(Accounts.default_org_id())

      on_exit(fn -> KilnCMS.Cache.bust_branding(Accounts.default_org_id()) end)
    end

    test "a finished instance refuses a second finish from a stale tab", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")

      lv
      |> form("#setup-admin-form",
        admin: %{
          email: "late@example.com",
          password: "a-strong-password",
          password_confirmation: "a-strong-password"
        }
      )
      |> render_submit()

      lv |> form("#setup-site-form", site: %{}) |> render_submit()

      # Someone else finished first while this tab sat on the review step.
      seed_user(:admin)

      lv |> element("button[phx-click=finish]") |> render_click()
      assert_redirect(lv, ~p"/")

      refute Accounts.get_user_by_email!("late@example.com",
               authorize?: false,
               not_found_error?: false
             )
    end

    test "choosing admin approval keeps publishing an admin step", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")

      lv
      |> form("#setup-admin-form",
        admin: %{
          email: "reviewed@example.com",
          password: "a-strong-password",
          password_confirmation: "a-strong-password"
        }
      )
      |> render_submit()

      html = lv |> form("#setup-site-form", site: %{editors_publish: "false"}) |> render_submit()
      assert html =~ "An admin approves everything"

      lv |> element("button[phx-click=finish]") |> render_click()
      assert_redirect(lv, ~p"/sign-in")

      refute KilnCMS.CMS.EditorialSettings.editors_can_publish?(Accounts.default_org_id())
    end

    test "a password mismatch stays on step 1 with the problem named", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")

      html =
        lv
        |> form("#setup-admin-form",
          admin: %{
            email: "owner@example.com",
            password: "a-strong-password",
            password_confirmation: "a-different-password"
          }
        )
        |> render_submit()

      assert html =~ "The passwords don&#39;t match."
      assert has_element?(lv, "#setup-admin-form")
    end

    test "branding is optional — an all-default site step writes no row", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/setup")

      lv
      |> form("#setup-admin-form",
        admin: %{
          email: "plain@example.com",
          password: "a-strong-password",
          password_confirmation: "a-strong-password"
        }
      )
      |> render_submit()

      lv |> form("#setup-site-form", site: %{}) |> render_submit()
      lv |> element("button[phx-click=finish]") |> render_click()
      assert_redirect(lv, ~p"/sign-in")

      assert {:ok, []} = CMS.list_site_branding(tenant: nil, authorize?: false)
    end
  end

  defp seed_user(role) do
    Ash.Seed.seed!(User, %{
      email: "setup-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password1234!"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end
end
