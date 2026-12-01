defmodule KilnCMSWeb.FormRedirectTest do
  @moduledoc """
  What a visitor gets after a successful submission to a form with a redirect
  (#2264), through the real request pipeline: on Kiln's own page, in an embed
  and over JSON.

  `KilnCMS.Forms.RedirectTest`, `RedirectSaveTest` and `RedirectResultTest`
  cover which redirects are allowed. Here: which response each one becomes,
  that nothing submitted can change it, and that a failed check after the entry
  is stored is the same page a form with no redirect shows.

  `async: false`: one test turns human verification on
  (`KilnCMS.ChallengeFixtures.enable!/1`) and another changes
  `:public_base_url`, and both are node-wide.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 2]
  import KilnCMS.Test.FailingReads

  alias KilnCMS.ChallengeFixtures
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Form
  alias KilnCMS.CMS.SiteFormRedirects

  @moduletag :capture_log

  @partner "https://partner.example"
  @away "https://partner.example/thanks?a=1&b=2#top"
  # Plug's default. "private" is what keeps a shared cache from storing it.
  @default_cache "max-age=0, private, must-revalidate"

  setup do
    org = org("fredir", custom_domain: "own-#{uniq()}.example")
    row = Ash.Seed.seed!(SiteFormRedirects, %{org_id: org.id, redirect_origins: [@partner]})
    %{org: org, row: row}
  end

  defp uniq, do: System.unique_integer([:positive])

  defp form!(org, url, attrs \\ %{}) do
    opts = [authorize?: false, tenant: org.id]

    # Seeded, so a form can hold a redirect its save would refuse.
    form =
      Ash.Seed.seed!(
        Form,
        Map.merge(
          %{
            name: "Contact",
            slug: "fredir-#{uniq()}",
            success_message: "Merci!",
            org_id: org.id,
            redirect_url: url
          },
          attrs
        )
      )

    CMS.create_form_field!(
      %{form_id: form.id, name: "email", label: "Email", field_type: :email, required: true},
      opts
    )

    CMS.create_form_field!(
      %{form_id: form.id, name: "url", label: "Web address", field_type: :text, position: 1},
      opts
    )

    form
  end

  defp submit(org, form, params \\ %{}, prefix \\ "") do
    build_conn()
    |> unique_ip()
    |> org_conn(org)
    |> post("#{prefix}/forms/#{form.slug}", Map.merge(%{"email" => "a@b.co"}, params))
  end

  defp submit_embed(org, form, params \\ %{}),
    do: submit(org, form, Map.put(params, "_kiln_embed", "1"))

  defp submit_json(org, form, params \\ %{}) do
    build_conn()
    |> unique_ip()
    |> org_conn(org)
    |> put_req_header("content-type", "application/json")
    |> post("/api/forms/#{form.slug}", Jason.encode!(Map.merge(%{"email" => "a@b.co"}, params)))
  end

  defp submissions(org, form),
    do: CMS.recent_form_submissions!(form.id, authorize?: false, tenant: org.id)

  defp header(conn, name), do: get_resp_header(conn, name)

  # Every page has its own nonce and CSRF token. Nothing else may differ.
  defp without_nonce(text) do
    text
    |> String.replace(~r/nonce(-|=")[^'"]+/, "nonce")
    |> String.replace(~r/(name="csrf-token" content=")[^"]+/, "\\1")
  end

  defp doc(conn), do: conn.resp_body |> LazyHTML.from_document()

  defp continue_link(conn), do: conn |> doc() |> LazyHTML.query("a[data-role=continue]")

  # Nothing that could move the visitor on, or let them.
  defp assert_plain_success(conn) do
    assert html_response(conn, 200) =~ "Merci!"
    assert header(conn, "refresh") == []
    assert header(conn, "location") == []
    assert Enum.empty?(continue_link(conn))
    refute conn.resp_body =~ "partner.example"
    refute conn.resp_body =~ ~r/http-equiv/i
    conn
  end

  describe "a path, on Kiln's own page" do
    test "is a 303 to exactly that path, once the entry is stored", %{org: org} do
      form = form!(org, "/thanks?x=1#y")
      conn = submit(org, form)

      assert redirected_to(conn, 303) == "/thanks?x=1#y"
      assert header(conn, "location") == ["/thanks?x=1#y"]
      assert header(conn, "cache-control") == ["no-store"]
      assert header(conn, "referrer-policy") == ["no-referrer"]
      assert header(conn, "refresh") == []
      assert [%{data: %{"email" => "a@b.co"}}] = submissions(org, form)
    end

    test "gets no locale prefix added", %{org: org} do
      assert redirected_to(submit(org, form!(org, "/thanks"), %{}, "/fr"), 303) == "/thanks"
    end

    # The test environment's base URL is plain HTTP, so this is the default
    # site, whose address is `http://localhost:4000`.
    test "a full address on the form's own site is one only on its own host", %{org: org} do
      default = KilnCMS.Accounts.default_org()
      url = "http://localhost:4000/thanks"
      form = form!(default, url)

      post_to = fn host, port ->
        %{build_conn() | host: host, port: port}
        |> unique_ip()
        |> post("/forms/#{form.slug}", %{"email" => "a@b.co"})
      end

      here = post_to.("localhost", 4000)
      assert redirected_to(here, 303) == "/thanks"

      # Another of the site's hosts: a relative redirect would stay on it.
      elsewhere = post_to.("www.example.com", 80)
      assert elsewhere.status == 200
      assert header(elsewhere, "location") == []
      assert header(elsewhere, "refresh") == ["0; url=" <> url]
      assert header(elsewhere, "cache-control") == [@default_cache]
      assert html_response(elsewhere, 200) =~ "another page"
      refute elsewhere.resp_body =~ "another site"

      assert submissions(org, form) == []
      assert length(submissions(default, form)) == 2
    end
  end

  describe "another site, on Kiln's own page" do
    test "is a page that moves on by itself, with a link and the address", %{org: org} do
      form = form!(org, @away)
      conn = submit(org, form)
      html = html_response(conn, 200)

      # Not a redirect: Chromium blocks one here (`form-action 'self'`).
      assert header(conn, "location") == []
      assert header(conn, "refresh") == ["0; url=" <> @away]
      assert header(conn, "referrer-policy") == ["no-referrer"]

      assert html =~ "Merci!"
      assert html =~ "another site"
      link = continue_link(conn)
      assert LazyHTML.attribute(link, "href") == [@away]
      assert LazyHTML.attribute(link, "rel") == ["noreferrer noopener"]
      assert LazyHTML.attribute(link, "target") == []
      assert LazyHTML.text(link) =~ "Continue"

      address = conn |> doc() |> LazyHTML.query("[data-role=redirect-address]")
      assert String.trim(LazyHTML.text(address)) == @away

      # Inside the site's own pages, in the visitor's language.
      assert html =~ "public-shell"
      assert html_response(submit(org, form, %{}, "/fr"), 200) =~ ~s(lang="fr")
      assert length(submissions(org, form)) == 2
    end

    # `no-store` would break Back in Chromium and Firefox. Without it, the
    # answer to a submission must still never be stored by a shared cache.
    test "can't be stored by a shared cache, and Back can still show it", %{org: org} do
      conn = submit(org, form!(org, @away))

      assert header(conn, "cache-control") == [@default_cache]
      [cache_control] = header(conn, "cache-control")
      directives = cache_control |> String.split(",") |> Enum.map(&String.trim/1)
      assert "private" in directives
      refute "no-store" in directives
      refute Enum.any?(directives, &String.starts_with?(&1, ["public", "s-maxage", "max-age=1"]))

      for name <- ~w(cdn-cache-control surrogate-control expires etag last-modified) do
        assert header(conn, name) == [], name
      end
    end

    test "has the policy and scripts of the normal success page", %{org: org} do
      away = submit(org, form!(org, @away))
      plain = submit(org, form!(org, nil))

      assert Enum.map(header(away, "content-security-policy"), &without_nonce/1) ==
               Enum.map(header(plain, "content-security-policy"), &without_nonce/1)

      assert hd(header(away, "content-security-policy")) =~ "form-action 'self'"

      scripts = fn conn ->
        conn |> doc() |> LazyHTML.query("script") |> LazyHTML.attribute("src")
      end

      assert scripts.(away) == scripts.(plain)
      refute away.resp_body =~ ~r/http-equiv/i
    end

    test "the address can't add HTML", %{org: org} do
      conn = submit(org, form!(org, @away))
      assert conn.resp_body =~ ~s(href="https://partner.example/thanks?a=1&amp;b=2#top")
      refute conn.resp_body =~ "a=1&b=2"
    end
  end

  describe "nothing submitted can choose where a visitor goes" do
    @names ~w(redirect redirect_url _kiln_redirect redirect_to return_to return next
              continue url location refresh slug org_id success_url)

    test "not a field, a query parameter or a header", %{org: org} do
      evil = "https://evil.example/x"
      extra = Map.new(@names -- ["slug"], &{&1, evil})
      query = URI.encode_query(Map.put(extra, "form", %{} |> inspect()))

      for {url, check} <- [
            {"/thanks", &(redirected_to(&1, 303) == "/thanks")},
            {@away, &(header(&1, "refresh") == ["0; url=" <> @away])},
            {nil, &(assert_plain_success(&1).status == 200)}
          ] do
        form = form!(org, url)

        conn =
          build_conn()
          |> unique_ip()
          |> org_conn(org)
          |> put_req_header("referer", evil)
          |> put_req_header("origin", "https://evil.example")
          |> put_req_header("x-forwarded-host", "evil.example")
          |> post("/forms/#{form.slug}?#{query}", Map.put(extra, "email", "a@b.co"))

        assert check.(conn)
        refute conn.resp_body =~ "evil.example"
        refute inspect(conn.resp_headers) =~ "evil.example"

        embedded = submit_embed(org, form, extra)
        refute embedded.resp_body =~ "evil.example"

        json = submit_json(org, form, extra) |> json_response(200)
        assert Map.get(json, "redirect_url") == url
      end
    end

    test "no answer is added to the address", %{org: org} do
      for url <- ["/thanks", @away] do
        form = form!(org, url)
        conn = submit(org, form, %{"email" => "private@person.example", "url" => "secret-note"})
        out = inspect(conn.resp_headers) <> conn.resp_body

        for private <- ["person.example", "secret-note", hd(submissions(org, form)).id, form.id] do
          refute out =~ private
        end
      end
    end
  end

  describe "a redirect that can't be used is the normal success page" do
    defp same_page_as_no_redirect(conn, org) do
      plain = submit(org, form!(org, nil))
      assert_plain_success(conn)
      assert without_nonce(conn.resp_body) == without_nonce(plain.resp_body)

      headers = fn conn ->
        conn.resp_headers
        |> Enum.reject(fn {name, _value} -> name == "x-request-id" or name =~ "ratelimit" end)
        |> Enum.map(fn {name, value} -> {name, without_nonce(value)} end)
        |> Enum.sort()
      end

      assert headers.(conn) == headers.(plain)
    end

    test "when its site has been removed from the list", %{org: org, row: row} do
      form = form!(org, @away)
      assert header(submit(org, form), "refresh") == ["0; url=" <> @away]

      CMS.update_site_form_redirects!(row, %{redirect_origins: []},
        authorize?: false,
        tenant: org.id
      )

      same_page_as_no_redirect(submit(org, form), org)
      assert length(submissions(org, form)) == 2
    end

    test "when the list or the form can't be read after the entry is stored", %{org: org} do
      form = form!(org, @away)

      for resource <- [:site_form_redirects, :form] do
        before = length(submissions(org, form))

        # `:form` is read twice: once to accept the submission, as
        # `active_by_slug`, and once after. Only the second must fail.
        conn = fail_reads(resource, fn -> submit(org, form) end, action: :read)
        same_page_as_no_redirect(conn, org)
        assert length(submissions(org, form)) == before + 1

        embedded = fail_reads(resource, fn -> submit_embed(org, form) end, action: :read)
        assert_plain_success(embedded)
        assert length(submissions(org, form)) == before + 2

        json = fail_reads(resource, fn -> submit_json(org, form) end, action: :read)
        assert json_response(json, 200) == %{"ok" => true, "message" => "Merci!"}
        assert length(submissions(org, form)) == before + 3
      end
    end

    test "when the stored value isn't safe", %{org: org} do
      for value <- [
            "//evil.example",
            "/\\evil.example",
            "/a\r\nSet-Cookie: x=1",
            "https://partner.example/\r\nSet-Cookie: x=1",
            "https://partner.example:/x",
            "https://@partner.example/x",
            "https://partner.example.evil.example/x",
            "javascript:alert(1)"
          ] do
        form = form!(org, value)
        same_page_as_no_redirect(submit(org, form), org)
        assert_plain_success(submit_embed(org, form))
        refute Map.has_key?(json_response(submit_json(org, form), 200), "redirect_url")
        assert length(submissions(org, form)) == 3
      end
    end
  end

  describe "a submission that isn't stored, or is kept aside" do
    test "a honeypot gets the same response, and nothing is stored", %{org: org} do
      local = form!(org, "/thanks")
      away = form!(org, @away)
      plain = form!(org, nil)
      trap = %{"website" => "http://spam.example"}

      assert redirected_to(submit(org, local, trap), 303) == "/thanks"

      for form <- [away, plain] do
        real = submit(org, form)
        fake = submit(org, form, trap)
        assert fake.status == real.status
        assert header(fake, "refresh") == header(real, "refresh")
        assert header(fake, "cache-control") == header(real, "cache-control")
        assert without_nonce(fake.resp_body) == without_nonce(real.resp_body)

        assert submit_embed(org, form, trap).resp_body == submit_embed(org, form).resp_body

        assert json_response(submit_json(org, form, trap), 200) ==
                 json_response(submit_json(org, form), 200)

        # One entry each from the page, the embed and the API.
        assert length(submissions(org, form)) == 3
      end

      assert submissions(org, local) == []
    end

    test "spam gets the same response as any entry", %{org: org} do
      CMS.save_form_spam_settings!(%{keywords: ["casino"]}, authorize?: false, tenant: org.id)

      for {url, check} <- [
            {"/thanks", &(redirected_to(&1, 303) == "/thanks")},
            {@away, &(header(&1, "refresh") == ["0; url=" <> @away])}
          ] do
        form = form!(org, url)
        assert check.(submit(org, form, %{"url" => "casino casino casino"}))
        assert [%{status: :spam}] = submissions(org, form)
      end
    end

    test "an entry held for review gets the same response", %{org: org} do
      ChallengeFixtures.enable!()
      form = form!(org, @away, %{challenge: :always})

      assert header(submit(org, form), "refresh") == ["0; url=" <> @away]
      assert [%{challenge: :missing}] = submissions(org, form)

      body = json_response(submit_json(org, form), 200)
      assert %{"challenge" => "held", "redirect_url" => @away} = body
    end

    test "a refused submission and a missing form never redirect", %{org: org} do
      form = form!(org, "/thanks")
      refused = submit(org, form, %{"email" => "nope"})
      assert html_response(refused, 422)
      assert header(refused, "location") == []

      gone = form!(org, @away, %{active: false})
      missing = submit(org, gone)
      assert html_response(missing, 404)
      assert header(missing, "refresh") == []
      assert submissions(org, form) ++ submissions(org, gone) == []
    end

    # An error while the entry is being stored was a 500 before, and still is.
    test "an error before the entry is stored isn't hidden", %{org: org} do
      form = form!(org, "/thanks")

      assert_raise Ash.Error.Unknown, fn ->
        fail_reads(:form_spam_settings, fn -> submit(org, form) end)
      end

      assert submissions(org, form) == []
    end
  end

  describe "in an embed" do
    test "shows the message, a link out of the frame, and the address", %{org: org} do
      form = form!(org, @away)
      conn = submit_embed(org, form)
      html = html_response(conn, 200)

      # Never moves on by itself.
      assert header(conn, "refresh") == []
      assert header(conn, "location") == []
      refute html =~ ~r/http-equiv/i

      assert html =~ "Merci!"
      assert html =~ "kiln-embed-body"
      link = continue_link(conn)
      assert LazyHTML.attribute(link, "href") == [@away]
      assert LazyHTML.attribute(link, "target") == ["_top"]
      assert LazyHTML.attribute(link, "rel") == ["noreferrer noopener"]
      assert LazyHTML.text(link) =~ "Continue"

      address = conn |> doc() |> LazyHTML.query("[data-role=redirect-address]")
      assert String.trim(LazyHTML.text(address)) == @away
      # A sandboxed frame can block the link.
      assert html =~ "If the link doesn&#39;t open"
    end

    test "a path is a full address on the form's own site", %{org: org} do
      conn = submit_embed(org, form!(org, "/thanks?a=1&b=2"))
      own = "http://#{org.custom_domain}:4000/thanks?a=1&b=2"

      assert LazyHTML.attribute(continue_link(conn), "href") == [own]
      assert header(conn, "location") == []
      assert conn.resp_body =~ "a=1&amp;b=2"
      refute conn.resp_body =~ "a=1&b=2"
      refute conn.resp_body =~ "localhost"
    end

    test "leaves the link out when the form's site has no usable address" do
      previous = Application.fetch_env!(:kiln_cms, :public_base_url)
      on_exit(fn -> Application.put_env(:kiln_cms, :public_base_url, previous) end)
      Application.put_env(:kiln_cms, :public_base_url, "https://bad_host")

      org = KilnCMS.Accounts.default_org()
      form = form!(org, "/thanks")

      post_form = fn params ->
        build_conn()
        |> unique_ip()
        |> post("/forms/#{form.slug}", Map.put(params, "email", "a@b.co"))
      end

      assert_plain_success(post_form.(%{"_kiln_embed" => "1"}))
      assert length(submissions(org, form)) == 1
      # Kiln's own page doesn't need one.
      assert redirected_to(post_form.(%{}), 303) == "/thanks"
    end

    test "keeps its framing policy and its cache header", %{org: org} do
      away = submit_embed(org, form!(org, @away))
      plain = submit_embed(org, form!(org, nil))

      for name <- ~w(content-security-policy cache-control referrer-policy x-frame-options) do
        assert header(away, name) == header(plain, name), name
      end
    end
  end

  describe "over JSON" do
    test "has redirect_url as saved, and everything else as before", %{org: org} do
      for url <- ["/thanks?x=1", @away] do
        conn = submit_json(org, form!(org, url))

        assert json_response(conn, 200) == %{
                 "ok" => true,
                 "message" => "Merci!",
                 "redirect_url" => url
               }

        assert header(conn, "location") == []
        assert header(conn, "refresh") == []
      end

      default = KilnCMS.Accounts.default_org()
      form = form!(default, "http://localhost:4000/thanks")

      body =
        build_conn()
        |> unique_ip()
        |> post("/api/forms/#{form.slug}", %{"email" => "a@b.co"})
        |> json_response(200)

      assert body["redirect_url"] == "http://localhost:4000/thanks"
    end

    test "leaves it out with no redirect, and when refused", %{org: org} do
      assert json_response(submit_json(org, form!(org, nil)), 200) ==
               %{"ok" => true, "message" => "Merci!"}

      form = form!(org, "/thanks")
      refused = json_response(submit_json(org, form, %{"email" => "nope"}), 422)
      assert Map.keys(refused) == ["errors", "ok"]
    end

    test "the schema doesn't have it", %{org: org} do
      form = form!(org, @away)
      conn = build_conn() |> unique_ip() |> org_conn(org) |> get("/api/forms/#{form.slug}")

      assert json_response(conn, 200)["slug"] == form.slug
      refute conn.resp_body =~ "redirect"
      refute conn.resp_body =~ "partner.example"
    end
  end
end
