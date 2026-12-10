defmodule KilnCMSWeb.Plugs.SiteStorageCspTest do
  @moduledoc """
  A site's own bucket origin in the CSP of the pages `:public_form` serves
  (#3266): a form's on-site thank-you page and the newsletter unsubscribe page
  render the site's public chrome (#2338), so they must admit the logo and
  brand images a site with its own object storage (#1559) serves from its
  bucket. A site without a storage profile keeps its header byte for byte.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.CMS
  alias KilnCMS.Newsletter
  alias KilnCMSWeb.Plugs.SiteStorageCsp

  @storage %{
    enabled: true,
    endpoint: "https://s3.site.example",
    region: "auto",
    bucket: "site-bucket",
    public_base_url: "https://cdn.site.example/site-bucket",
    access_key_id: "SITEKEY",
    secret_access_key: "site-secret"
  }

  defp site!(storage?) do
    org = org("ssc-#{System.unique_integer([:positive])}")

    if storage? do
      CMS.save_site_storage!(@storage, tenant: org, authorize?: false)
      KilnCMS.Cache.bust_site_storage_hosts(org.id)
    end

    org
  end

  defp form!(org) do
    actor =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "ssc-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    opts = [actor: actor, tenant: org]

    form =
      CMS.create_form!(
        %{
          name: "Contact",
          slug: "ssc-#{System.unique_integer([:positive])}",
          success_message: "Merci!"
        },
        opts
      )

    CMS.create_form_field!(
      %{form_id: form.id, name: "email", label: "Email", field_type: :email, required: true},
      opts
    )

    form
  end

  defp subscriber!(org) do
    Newsletter.subscribe!(%{email: "ssc-#{System.unique_integer([:positive])}@example.com"},
      tenant: org,
      authorize?: false
    )
  end

  defp thank_you(conn, org) do
    form = form!(org)

    conn
    |> org_conn(org)
    |> unique_ip()
    |> post("/forms/#{form.slug}", %{"email" => "visitor@example.com"})
  end

  defp unsubscribe_page(conn, org) do
    sub = subscriber!(org)

    conn
    |> org_conn(org)
    |> unique_ip()
    |> get(~p"/newsletter/unsubscribe/#{sub.unsubscribe_token}")
  end

  defp csp(conn) do
    [policy] = get_resp_header(conn, "content-security-policy")
    policy
  end

  defp assert_bucket_admitted(policy) do
    assert policy =~ ~r/(^|; )img-src [^;]*https:\/\/cdn\.site\.example(;|$)/
    assert policy =~ ~r/(^|; )media-src [^;]*https:\/\/cdn\.site\.example(;|$)/
    refute policy =~ ~r/script-src [^;]*cdn\.site\.example/
  end

  describe "a site with its own storage" do
    test "the form thank-you page admits the bucket origin", %{conn: conn} do
      conn = thank_you(conn, site!(true))

      assert html_response(conn, 200) =~ "Merci!"
      assert_bucket_admitted(csp(conn))
    end

    test "the newsletter unsubscribe page admits the bucket origin", %{conn: conn} do
      conn = unsubscribe_page(conn, site!(true))

      assert html_response(conn, 200)
      assert_bucket_admitted(csp(conn))
    end
  end

  describe "a site without its own storage" do
    # The plug must leave the header exactly as `put_browser_csp` wrote it.
    # Two checks: running it again for this site changes nothing, and the
    # page's policy is the storage site's with only the bucket origin taken
    # out (the per-request nonce normalized, since it differs per response).
    test "keeps the thank-you page's header byte for byte", %{conn: conn} do
      org = site!(false)
      policy = conn |> thank_you(org) |> csp()

      assert rerun(policy, org) == policy
      assert unnonce(policy) == conn |> thank_you(site!(true)) |> csp() |> without_bucket()
    end

    test "keeps the unsubscribe page's header byte for byte", %{conn: conn} do
      org = site!(false)
      policy = conn |> unsubscribe_page(org) |> csp()

      assert rerun(policy, org) == policy
      assert unnonce(policy) == conn |> unsubscribe_page(site!(true)) |> csp() |> without_bucket()
    end
  end

  defp rerun(policy, org) do
    Phoenix.ConnTest.build_conn()
    |> Plug.Conn.assign(:current_org, org)
    |> Plug.Conn.put_resp_header("content-security-policy", policy)
    |> SiteStorageCsp.call([])
    |> csp()
  end

  defp without_bucket(policy),
    do: policy |> String.replace(" https://cdn.site.example", "") |> unnonce()

  defp unnonce(policy), do: String.replace(policy, ~r/'nonce-[^']+'/, "'nonce-N'")
end
