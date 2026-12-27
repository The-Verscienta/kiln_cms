defmodule KilnCMSWeb.SiteChallengeFormsTest do
  @moduledoc """
  Two sites side by side, one with its own human-verification keys (#2505): the
  widget, the Content-Security-Policy, the page's ETag, the headless schema and
  the verdict each use that site's own provider and keys, and the other site
  sees no difference.

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` writes application env
  and an OS variable, both node-wide.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import KilnCMS.ChallengeFixtures

  alias KilnCMS.Cache
  alias KilnCMS.Challenge
  alias KilnCMS.CMS
  alias KilnCMS.FormFixtures

  @moduletag :capture_log

  @operator_csp "https://challenge.test"
  @site_csp "https://challenges.cloudflare.com"

  setup do
    Cache.bust_published()
    enable!()
    admin = FormFixtures.admin()
    own = KilnCMS.OrgFixtures.org("scf-own")
    other = KilnCMS.OrgFixtures.org("scf-other")

    CMS.save_site_challenge_settings!(
      %{provider: "turnstile", site_key: "own-site-key", secret_key: "own-secret"},
      tenant: own,
      actor: admin
    )

    on_exit(fn -> Cache.bust_site_challenge(own.id) end)

    %{
      admin: admin,
      own: own,
      other: other,
      own_form: FormFixtures.form!(%{challenge: :always}, actor: admin, tenant: own),
      other_form: FormFixtures.form!(%{challenge: :always}, actor: admin, tenant: other)
    }
  end

  defp header(conn, name), do: conn |> get_resp_header(name) |> List.first()
  defp csp(conn), do: header(conn, "content-security-policy")

  defp fetch(org, path), do: build_conn() |> org_conn(org) |> unique_ip() |> get(path)

  defp page!(org, form) do
    Ash.Seed.seed!(
      CMS.Page,
      %{
        title: "A page",
        slug: "scf-#{System.unique_integer([:positive])}",
        state: :published,
        blocks:
          KilnCMS.TypedFixtures.typed_blocks([
            %{type: :form, content: form.slug, data: %{"form_slug" => form.slug}, order: 0}
          ])
      },
      tenant: org
    )
  end

  defp siteverify(hostname) do
    Req.Test.stub(Challenge, fn conn ->
      Req.Test.json(conn, %{"success" => true, "hostname" => hostname, "action" => "form"})
    end)
  end

  defp break_reads(org) do
    KilnCMS.Repo.query!(
      "ALTER TABLE site_challenge_settings DROP CONSTRAINT site_challenge_settings_mode_must_be_known"
    )

    set_mode(org, "no-such-mode")
  end

  defp set_mode(org, mode) do
    KilnCMS.Repo.update_all(
      from(r in "site_challenge_settings", where: r.org_id == type(^org.id, :binary_id)),
      set: [mode: mode]
    )

    Cache.bust_site_challenge(org.id)
  end

  test "each site's form page has its own widget and lets only its provider in", ctx do
    own = fetch(ctx.own, "/forms/#{ctx.own_form.slug}")
    html = html_response(own, 200)
    assert html =~ ~s(data-sitekey="own-site-key")
    assert html =~ "challenges.cloudflare.com/turnstile"
    assert csp(own) =~ @site_csp
    refute csp(own) =~ @operator_csp
    refute html =~ "own-secret"

    other = fetch(ctx.other, "/forms/#{ctx.other_form.slug}")
    assert html_response(other, 200) =~ ~s(data-sitekey="test-site-key")
    assert csp(other) =~ @operator_csp
    refute csp(other) =~ @site_csp
  end

  test "a content page does too, and a key change moves only that site's ETag", ctx do
    own_page = page!(ctx.own, ctx.own_form)
    other_page = page!(ctx.other, ctx.other_form)

    own = fetch(ctx.own, "/#{own_page.slug}")
    assert html_response(own, 200) =~ ~s(data-sitekey="own-site-key")
    assert csp(own) =~ @site_csp
    refute csp(own) =~ @operator_csp

    other = fetch(ctx.other, "/#{other_page.slug}")
    assert html_response(other, 200) =~ ~s(data-sitekey="test-site-key")
    refute csp(other) =~ @site_csp

    [row] = CMS.list_site_challenge_settings!(tenant: ctx.own, authorize?: false)

    CMS.update_site_challenge_settings!(row, %{site_key: "rotated"},
      tenant: ctx.own,
      actor: ctx.admin
    )

    moved = fetch(ctx.own, "/#{own_page.slug}")
    assert html_response(moved, 200) =~ ~s(data-sitekey="rotated")
    refute header(moved, "etag") == header(own, "etag")
    assert header(fetch(ctx.other, "/#{other_page.slug}"), "etag") == header(other, "etag")
  end

  test "each site's submission is verified with its own keys", ctx do
    siteverify("#{ctx.own.slug}.#{KilnCMSWeb.Tenant.base_host()}")
    params = %{"email" => "a@b.co", "_kiln_challenge" => "pass"}

    for {org, form} <- [{ctx.own, ctx.own_form}, {ctx.other, ctx.other_form}] do
      conn = build_conn() |> org_conn(org) |> unique_ip() |> post("/forms/#{form.slug}", params)
      assert html_response(conn, 200) =~ "Merci!"

      assert [%{challenge: :passed, status: :new}] =
               CMS.recent_form_submissions!(form.id, authorize?: false, tenant: org)
    end

    # Once, for the site on the operator's keys.
    assert_received {:challenge_verify, "pass", _}
    refute_received {:challenge_verify, _, _}
  end

  test "the headless schema describes the site's own provider and key", ctx do
    own = ctx.own |> fetch("/api/forms/#{ctx.own_form.slug}") |> json_response(200)
    other = ctx.other |> fetch("/api/forms/#{ctx.other_form.slug}") |> json_response(200)

    assert inspect(own, limit: :infinity) =~ "own-site-key"
    refute inspect(own, limit: :infinity) =~ "test-site-key"
    assert inspect(other, limit: :infinity) =~ "test-site-key"
    refute inspect(other, limit: :infinity) =~ "own-site-key"
  end

  test "sign-in keeps the operator's provider on a site with its own keys", ctx do
    config = Challenge.config()
    assert config.site_key == "test-site-key"

    html = ctx.own |> fetch("/sign-in") |> html_response(200)
    refute html =~ "own-site-key"
    refute csp(fetch(ctx.own, "/sign-in")) =~ @site_csp
  end

  describe "while the site's settings can't be read" do
    test "nothing drawn from them is stored, and entries are held", ctx do
      page = page!(ctx.own, ctx.own_form)
      healthy = fetch(ctx.own, "/#{page.slug}")
      break_reads(ctx.own)

      for path <- ["/#{page.slug}", "/forms/#{ctx.own_form.slug}"] do
        conn = fetch(ctx.own, path)
        html = html_response(conn, 200)
        refute html =~ "data-kiln-challenge"
        assert header(conn, "cache-control") =~ "no-store"
      end

      refute header(fetch(ctx.own, "/#{page.slug}"), "etag") == header(healthy, "etag")

      schema = ctx.own |> fetch("/api/forms/#{ctx.own_form.slug}")
      assert %{"challenge" => nil} = json_response(schema, 200)

      answer =
        build_conn()
        |> org_conn(ctx.own)
        |> unique_ip()
        |> post("/api/forms/#{ctx.own_form.slug}", %{"email" => "a@b.co"})
        |> json_response(200)

      assert inspect(answer) =~ "held"

      assert [%{challenge: :unavailable, status: :spam}] =
               CMS.recent_form_submissions!(ctx.own_form.id, authorize?: false, tenant: ctx.own)
    end

    test "a bot in the honeypot is told the same as everyone else", ctx do
      break_reads(ctx.own)

      answer = fn params ->
        build_conn()
        |> org_conn(ctx.own)
        |> unique_ip()
        |> post("/api/forms/#{ctx.own_form.slug}", params)
        |> json_response(200)
      end

      honeypot = KilnCMS.Forms.honeypot_field()

      assert answer.(%{"email" => "a@b.co", honeypot => "x"}) == answer.(%{"email" => "a@b.co"})
    end

    test "the other site is untouched", ctx do
      break_reads(ctx.own)
      conn = fetch(ctx.other, "/forms/#{ctx.other_form.slug}")
      assert html_response(conn, 200) =~ ~s(data-sitekey="test-site-key")
    end
  end
end
