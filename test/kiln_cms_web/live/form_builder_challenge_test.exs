defmodule KilnCMSWeb.FormBuilderChallengeTest do
  @moduledoc """
  The form builder's human-verification setting (#2249): a toggle on the
  General tab, disabled with a reason while no form can ask for a check, and
  what the check decided shown against each entry.

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` writes application env
  and an OS variable, both node-wide.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.ChallengeFixtures
  import Phoenix.LiveViewTest

  alias KilnCMS.CMS
  alias KilnCMS.Forms

  @password "password123456"

  defp admin do
    email = "fbc-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp open(conn, admin, form) do
    {:ok, lv, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)
      |> live(~p"/editor/forms/#{form.id}")

    lv |> element(~s(#form-builder-tabs button[phx-value-tab="general"])) |> render_click()
    lv
  end

  defp save_general(lv, form, extra) do
    lv
    |> form(
      "section form[phx-submit=save_form]",
      %{form: Map.merge(%{name: form.name, slug: form.slug, active: "true"}, extra)}
    )
    |> render_submit()
  end

  test "an admin switches the check on and off", %{conn: conn} do
    enable!()
    admin = admin()
    form = KilnCMS.FormFixtures.form!(%{}, actor: admin)
    lv = open(conn, admin, form)

    refute has_element?(lv, "#gf-challenge[disabled]")
    assert render(lv) =~ "_kiln_challenge"

    assert save_general(lv, form, %{challenge: "always"}) =~ "Saved."
    assert CMS.get_form!(form.id, authorize?: false).challenge == :always

    assert save_general(lv, form, %{challenge: "off"}) =~ "Saved."
    assert CMS.get_form!(form.id, authorize?: false).challenge == :off
  end

  test "while no form can ask, an off toggle is disabled and a save leaves it alone",
       %{conn: conn} do
    enable!(forms: false)
    admin = admin()
    form = KilnCMS.FormFixtures.form!(%{}, actor: admin)

    lv = open(conn, admin, form)

    assert has_element?(lv, "#gf-challenge[disabled]")
    assert render(lv) =~ "isn&#39;t available on this deployment"

    assert save_general(lv, form, %{name: "Renamed"}) =~ "Saved."
    updated = CMS.get_form!(form.id, authorize?: false)
    assert updated.name == "Renamed"
    assert updated.challenge == :off
  end

  test "while no form can ask, a form that has the check on can still be renamed and switched off",
       %{conn: conn} do
    enable!()
    admin = admin()
    form = KilnCMS.FormFixtures.form!(%{challenge: :always}, actor: admin)
    enable!(forms: false)

    lv = open(conn, admin, form)

    refute has_element?(lv, "#gf-challenge[disabled]")
    assert render(lv) =~ "isn&#39;t available on this deployment"

    assert save_general(lv, form, %{name: "Renamed", challenge: "always"}) =~ "Saved."
    updated = CMS.get_form!(form.id, authorize?: false)
    assert updated.name == "Renamed"
    assert updated.challenge == :always

    assert save_general(lv, form, %{challenge: "off"}) =~ "Saved."
    assert CMS.get_form!(form.id, authorize?: false).challenge == :off
  end

  describe "a site's own settings (#2505)" do
    defp site_settings!(admin, attrs) do
      org_id = KilnCMS.Accounts.default_org_id()
      on_exit(fn -> KilnCMS.Cache.bust_site_challenge(org_id) end)
      CMS.save_site_challenge_settings!(attrs, actor: admin, tenant: org_id)
    end

    @own_keys %{provider: "turnstile", site_key: "own", secret_key: "own-secret"}

    test "say why the check isn't available, and where to change it", %{conn: conn} do
      enable!(provider: nil, site_key: nil)
      admin = admin()
      form = KilnCMS.FormFixtures.form!(%{}, actor: admin)

      lv = open(conn, admin, form)
      assert has_element?(lv, "#gf-challenge[disabled]")
      assert render(lv) =~ "No human-verification provider is set up."
      assert has_element?(lv, ~s(#gf-challenge-settings[href="/editor/human-verification"]))

      row = site_settings!(admin, %{mode: :off})
      assert render(open(conn, admin, form)) =~ "turned off for every form on this site"

      CMS.update_site_challenge_settings!(row, Map.put(@own_keys, :mode, :inherit),
        actor: admin,
        tenant: row.org_id
      )

      lv = open(conn, admin, form)
      refute has_element?(lv, "#gf-challenge[disabled]")
      assert save_general(lv, form, %{challenge: "always"}) =~ "Saved."
    end

    test "that can't be used are called out on the Entries tab", %{conn: conn} do
      enable!()
      admin = admin()
      form = KilnCMS.FormFixtures.form!(%{challenge: :always}, actor: admin)
      site_settings!(admin, @own_keys)

      entries = fn ->
        lv = open(conn, admin, form)
        lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()
        lv
      end

      refute has_element?(entries.(), "#entries-challenge-broken")

      KilnCMS.Repo.query!("UPDATE site_challenge_settings SET secret_encrypted = '\\x00'")

      assert has_element?(
               entries.(),
               "#entries-challenge-broken a",
               "Human verification settings"
             )
    end
  end

  test "each entry shows what the check decided", %{conn: conn} do
    enable!()
    admin = admin()
    form = KilnCMS.FormFixtures.form!(%{challenge: :always}, actor: admin)
    active = Forms.get_active(form.slug)

    {:ok, _} = Forms.submit(active, %{"email" => "a@b.co", "_kiln_challenge" => "pass"})
    {:ok, _} = Forms.submit(active, %{"email" => "c@d.co"})

    lv = open(conn, admin, form)
    lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()
    html = render(lv)

    assert html =~ "Verified"
    assert html =~ "Held"
    assert html =~ "Held: sent without completing the check."
  end

  describe "help and held entries (#2503)" do
    defp held!(form, challenge, status \\ :spam) do
      Ash.Seed.seed!(KilnCMS.CMS.FormSubmission, %{
        form_id: form.id,
        org_id: form.org_id,
        data: %{"email" => "held-#{System.unique_integer([:positive])}@example.com"},
        status: status,
        challenge: challenge
      })
    end

    defp entries(lv) do
      lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()
      lv
    end

    test "entries held for an unserved host bring a notice that names the fix",
         %{conn: conn} do
      enable!()
      admin = admin()
      form = KilnCMS.FormFixtures.form!(%{challenge: :always}, actor: admin)
      held!(form, :wrong_host)
      held!(form, :wrong_host)
      # Neither counts: another reason, and one an admin already reviewed.
      held!(form, :missing)
      held!(form, :wrong_host, :reviewed)

      lv = conn |> open(admin, form) |> entries()

      notice = lv |> element("#entries-held-wrong-host") |> render()
      assert notice =~ "2 entries in Spam were held"
      assert notice =~ "CHALLENGE_HOSTNAMES"

      assert has_element?(
               lv,
               ~s(#entries-held-docs[href$="docs/human-verification.md#review-held-submissions"])
             )

      # Beside the status filters too, for a form that asks.
      assert has_element?(
               lv,
               ~s(#entries-spam-docs[href$="docs/human-verification.md#review-held-submissions"])
             )
    end

    test "past 1,000 such entries the notice stops counting", %{conn: conn} do
      enable!()
      admin = admin()
      form = KilnCMS.FormFixtures.form!(%{challenge: :always}, actor: admin)

      Ash.Seed.seed!(
        KilnCMS.CMS.FormSubmission,
        for i <- 1..1001 do
          %{
            form_id: form.id,
            org_id: form.org_id,
            data: %{"email" => "cap-#{i}@example.com"},
            status: :spam,
            challenge: :wrong_host
          }
        end
      )

      lv = conn |> open(admin, form) |> entries()

      notice = lv |> element("#entries-held-wrong-host") |> render()
      assert notice =~ "More than 1,000 entries in Spam were held"
      refute notice =~ "1001"
      assert has_element?(lv, "#entries-held-docs")
    end

    test "no notice without such entries", %{conn: conn} do
      enable!()
      admin = admin()
      form = KilnCMS.FormFixtures.form!(%{}, actor: admin)
      held!(form, :missing)

      lv = conn |> open(admin, form) |> entries()

      refute has_element?(lv, "#entries-held-wrong-host")
      # The form doesn't ask for a check: no held-entries help by the filters.
      refute has_element?(lv, "#entries-spam-docs")
    end

    test "the General tab's toggle links to the guide, available or not", %{conn: conn} do
      enable!()
      admin = admin()
      form = KilnCMS.FormFixtures.form!(%{}, actor: admin)
      lv = open(conn, admin, form)

      assert has_element?(
               lv,
               ~s(#gf-challenge-docs[href$="docs/human-verification.md#public-forms"])
             )

      enable!(forms: false)
      lv = open(conn, admin, form)

      assert has_element?(
               lv,
               ~s(#gf-challenge-docs[href$="docs/human-verification.md#public-forms"])
             )
    end

    test "a save re-reads whether forms can ask", %{conn: conn} do
      enable!(forms: false)
      admin = admin()
      form = KilnCMS.FormFixtures.form!(%{}, actor: admin)
      lv = open(conn, admin, form)
      assert has_element?(lv, "#gf-challenge[disabled]")

      # The operator configures it while the page is open. (`enable!/1`
      # merges over the config it finds, so `forms` must be set back.)
      enable!(forms: true)

      assert save_general(lv, form, %{name: "Renamed"}) =~ "Saved."
      refute has_element?(lv, "#gf-challenge[disabled]")
    end
  end

  describe "a provider visitors interact with (#2508)" do
    test "the General tab says visitors tick a checkbox", %{conn: conn} do
      enable!(provider: "recaptcha", providers: [])
      admin = admin()
      form = KilnCMS.FormFixtures.form!(%{}, actor: admin)
      lv = open(conn, admin, form)

      assert lv |> element("#gf-challenge-interactive") |> render() =~
               "Visitors will tick a checkbox before sending. " <>
                 "Without it, submissions are held in Spam for review."
    end

    test "a check that finishes on its own says nothing of a checkbox", %{conn: conn} do
      enable!()
      admin = admin()
      form = KilnCMS.FormFixtures.form!(%{}, actor: admin)
      lv = open(conn, admin, form)

      refute has_element?(lv, "#gf-challenge-interactive")
    end
  end
end
