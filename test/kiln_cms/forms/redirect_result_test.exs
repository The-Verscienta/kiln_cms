defmodule KilnCMS.Forms.RedirectResultTest do
  @moduledoc """
  The second check of a form's redirect, before it is used (#2264). The entry
  is already stored by then, so every failure must be the normal success
  message (`:none`), never a raise.

  `async: false`: `:public_base_url` is application config, and these tests
  change it.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures
  import KilnCMS.Test.FailingReads

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Form
  alias KilnCMS.Forms
  alias KilnCMS.Forms.Redirect
  alias KilnCMS.SystemActor

  # A database adapter whose every function throws.
  defmodule ThrowingAdapter do
    @moduledoc false
    def unquote(:"$handle_undefined_function")(_function, _args), do: throw("secret-thrown")
  end

  @moduletag :capture_log

  setup do
    previous = Application.fetch_env(:kiln_cms, :public_base_url)
    Application.put_env(:kiln_cms, :public_base_url, "https://main.example")

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:kiln_cms, :public_base_url, value)
        :error -> Application.delete_env(:kiln_cms, :public_base_url)
      end
    end)

    org = org("rres", custom_domain: "own-#{uniq()}.example")
    %{org: org, own: "https://" <> org.custom_domain}
  end

  defp uniq, do: System.unique_integer([:positive])

  # Seeded, so a row can hold what a save would refuse: one written before its
  # site was removed, or by something that never ran the checks.
  defp form(org, url, attrs \\ %{}) do
    Ash.Seed.seed!(
      Form,
      Map.merge(%{name: "F", slug: "rres-#{uniq()}", org_id: org.id, redirect_url: url}, attrs)
    )
  end

  defp allow(org, origins),
    do: Ash.Seed.seed!(CMS.SiteFormRedirects, %{org_id: org.id, redirect_origins: origins})

  defp after_submission(form, organization, served_on \\ {"main.example", 443}),
    do: Redirect.after_submission(form, organization, served_on)

  test "a form with no redirect has none, and logs nothing", %{org: org} do
    for url <- [nil, ""] do
      log =
        capture_log(fn -> assert :none == after_submission(form(org, url), org) end)

      refute log =~ "redirect"
    end
  end

  test "a path is used as stored, with its full address on the form's own site", %{
    org: org,
    own: own
  } do
    assert {:ok, result} = after_submission(form(org, "/thanks?x=1"), org)

    assert result == %{
             kind: :local,
             own_site?: true,
             target: "/thanks?x=1",
             saved: "/thanks?x=1",
             address: own <> "/thanks?x=1"
           }
  end

  test "a listed site's address is used", %{org: org} do
    allow(org, ["https://a.example"])

    assert {:ok, result} = after_submission(form(org, "https://a.example/x"), org)

    assert result == %{
             kind: :external,
             own_site?: false,
             target: "https://a.example/x",
             saved: "https://a.example/x",
             address: "https://a.example/x"
           }
  end

  test "goes by what is stored now, not by the form it is given", %{org: org} do
    form = form(org, "/old")
    stale = %{form | redirect_url: "https://evil.example/x", slug: "stale"}

    assert {:ok, %{target: "/old"}} = after_submission(stale, org)

    CMS.update_form!(form, %{redirect_url: "/new"}, authorize?: false, tenant: org)
    assert {:ok, %{target: "/new"}} = after_submission(stale, org)

    CMS.update_form!(form, %{redirect_url: nil}, authorize?: false, tenant: org)
    assert :none == after_submission(stale, org)
  end

  test "removing a site from the list stops its redirects at once", %{org: org} do
    row = allow(org, ["https://a.example"])
    form = form(org, "https://a.example/x")
    assert {:ok, _result} = after_submission(form, org)

    CMS.update_site_form_redirects!(row, %{redirect_origins: ["https://b.example"]},
      authorize?: false,
      tenant: org
    )

    assert :none == after_submission(form, org)
  end

  test "an entry stored in another spelling still matches its exact origin", %{org: org} do
    allow(org, ["HTTPS://A.Example:443"])

    assert {:ok, %{kind: :external}} =
             after_submission(form(org, "https://a.example/x"), org)

    assert :none == after_submission(form(org, "https://a.example:8443/x"), org)
  end

  test "another site's list allows nothing", %{org: org} do
    allow(org("rres-other"), ["https://a.example"])
    assert :none == after_submission(form(org, "https://a.example/x"), org)
  end

  test "every stored value is checked again, the same way as on save", %{org: org} do
    allow(org, ["https://a.example"])

    for value <- [
          "//evil.example",
          "/\\evil.example",
          "/a\r\nSet-Cookie: x=1",
          "/%0d%0aSet-Cookie:x",
          "/a/../b",
          "javascript:alert(1)",
          "http://a.example/x",
          "https://@a.example/x",
          "https://a.example:/x",
          "https://a.example:8443/x",
          "https://a.example./x",
          "https://a.example@evil.example/x",
          "https://a.example.evil.example/x",
          "https://a.example/\r\nX: 1",
          "https://a.example/\"><script>"
        ] do
      assert :none == after_submission(form(org, value), org), inspect(value)
    end
  end

  # `saved` is what the JSON API returns, so it must be what was checked. `U+0085`
  # is trimmed here, but not by a browser's URL parser.
  test "a stored value that isn't in its checked form isn't used", %{org: org, own: own} do
    allow(org, ["https://a.example"])

    for value <- [
          " /x",
          "/x\r\n\r\n",
          "\u0085https://a.example/x",
          "HTTPS://A.example/x",
          "https://a.example:443/x",
          own <> ":443/x"
        ] do
      # Written directly: Ash trims a string when it casts one.
      form = form(org, nil)

      KilnCMS.Repo.query!("UPDATE forms SET redirect_url = $1 WHERE id = $2", [
        value,
        Ecto.UUID.dump!(form.id)
      ])

      log = capture_log(fn -> assert :none == after_submission(form, org) end)
      assert log =~ ":not_normalized", inspect(value)
      refute log =~ "example"
    end
  end

  test "a path that has become the form's own address isn't used", %{org: org} do
    slug = "rres-self-#{uniq()}"
    form = form(org, "/forms/#{slug}", %{slug: slug})
    assert :none == after_submission(form, org)
  end

  describe "the form's own site" do
    test "an address there is a path only where the form was served", %{org: org, own: own} do
      host = org.custom_domain
      url = own <> "/x?y=1"
      form = form(org, url)

      # Port 80 or 443: a proxy that ends TLS can leave either one.
      for served_on <- [{host, 443}, {host, 80}, {String.upcase(host), 443}] do
        assert {:ok, %{kind: :local, target: "/x?y=1", saved: ^url, address: ^url}} =
                 after_submission(form, org, served_on)
      end

      # Anywhere else, a claimed `Host` included, it's the full address.
      for served_on <- [
            {"main.example", 443},
            {"evil.example", 443},
            {"www." <> host, 443},
            {host <> ".evil.example", 443},
            {host, 8443},
            {"", 443}
          ] do
        assert {:ok, %{kind: :external, own_site?: true, target: ^url, saved: ^url} = result} =
                 after_submission(form, org, served_on)

        assert result.address == url
      end
    end

    test "an IPv6 address is the same place with the brackets a request keeps" do
      Application.put_env(:kiln_cms, :public_base_url, "http://[::1]:4000")
      default = KilnCMS.Accounts.default_org()
      form = form(default, "http://[::1]:4000/x")

      assert {:ok, %{kind: :local, target: "/x"}} =
               after_submission(form, default, {"[::1]", 4000})
    end

    test "with a port of its own, only that port is the same place", %{org: org} do
      Application.put_env(:kiln_cms, :public_base_url, "https://main.example:8443")
      host = org.custom_domain
      form = form(org, "https://#{host}:8443/x")

      assert {:ok, %{kind: :local, target: "/x"}} = after_submission(form, org, {host, 8443})

      for port <- [80, 443, 4000] do
        assert {:ok, %{kind: :external}} = after_submission(form, org, {host, port})
      end
    end

    test "an old address of its own isn't used, unless it's listed", %{org: org, own: own} do
      form = form(org, own <> "/x")
      moved = %{org | custom_domain: "moved-#{uniq()}.example"}
      assert :none == after_submission(form, moved, {org.custom_domain, 443})

      allow(org, [own])

      assert {:ok, %{kind: :external, target: target}} =
               after_submission(form, moved, {org.custom_domain, 443})

      assert target == own <> "/x"
    end

    test "is checked again as a path, even when its origin is also listed", %{
      org: org,
      own: own
    } do
      allow(org, [own])
      assert :none == after_submission(form(org, own <> "//other"), org)
    end

    test "with no organization, or another site's, its address isn't used", %{
      org: org,
      own: own
    } do
      allow(org, ["https://a.example"])
      wrong = org("rres-wrong", custom_domain: "wrong-#{uniq()}.example")

      for organization <- [nil, org.id, wrong, %{id: org.id}] do
        assert :none == after_submission(form(org, own <> "/x"), organization)

        for other <- ["https://main.example/x", "https://#{wrong.custom_domain}/x"] do
          assert :none == after_submission(form(org, other), organization)
        end

        # These don't need one. A path then has no full address, rather than
        # one on the main site.
        assert {:ok, %{kind: :local, target: "/x", address: nil}} =
                 after_submission(form(org, "/x"), organization)

        assert {:ok, %{kind: :external, address: "https://a.example/x"}} =
                 after_submission(form(org, "https://a.example/x"), organization)
      end
    end
  end

  # What the form builder says. It must never disagree with what a submission
  # would do, so each case checks both.
  describe "stored_status/2" do
    defp status(form, org) do
      status = Redirect.stored_status(form, org)
      assert status in [:none, :unused] == (after_submission(form, org) == :none)
      status
    end

    test "says where the stored redirect goes", %{org: org, own: own} do
      allow(org, ["https://a.example"])

      assert status(form(org, nil), org) == :none
      assert status(form(org, "/x"), org) == :here
      assert status(form(org, own <> "/x"), org) == :here
      assert status(form(org, "https://a.example/x"), org) == :away
    end

    test "says when it isn't used", %{org: org, own: own} do
      slug = "rres-status-#{uniq()}"
      moved = %{org | custom_domain: "moved-#{uniq()}.example"}

      assert status(form(org, own <> "/x"), moved) == :unused
      assert status(form(org, "https://a.example/x"), org) == :unused
      assert status(form(org, "https://A.example/x"), org) == :unused
      assert status(form(org, "/forms/#{slug}", %{slug: slug}), org) == :unused

      for organization <- [nil, org.id],
          do: assert(status(form(org, own), organization) == :unused)
    end

    test "is :unused, and never raises, when the list can't be read", %{org: org} do
      allow(org, ["https://a.example"])
      form = form(org, "https://a.example/x")

      assert :unused == Forms.with_actor(nil, fn -> Redirect.stored_status(form, org) end)

      assert :unused ==
               fail_reads(:site_form_redirects, fn -> Redirect.stored_status(form, org) end)
    end
  end

  describe "a failure is the normal success message" do
    test "when the form or the list can't be read, and says so in the log", %{org: org} do
      allow(org, ["https://a.example"])
      external = form(org, "https://a.example/x")
      local = form(org, "/x")

      for actor <- [nil, SystemActor.new(:operator)], form <- [external, local] do
        log =
          capture_log(fn ->
            Forms.with_actor(actor, fn ->
              assert :none == after_submission(form, org)
            end)
          end)

        assert log =~ form.id
        refute log =~ "a.example"
      end
    end

    test "when the form has been deleted since", %{org: org} do
      form = form(org, "/x")
      CMS.destroy_form!(form, authorize?: false, tenant: org)
      assert :none == after_submission(form, org)
    end

    test "when the organization's address can't be built", %{org: org} do
      broken = %{org | custom_domain: nil, slug: {:not, :text}}

      assert_raise Protocol.UndefinedError, fn -> KilnCMSWeb.Tenant.base_url(broken) end

      log =
        capture_log(fn ->
          assert :none == after_submission(form(org, "/x"), broken)
        end)

      assert log =~ "Protocol.UndefinedError"
    end

    # A call to a pool that has stopped is an exit, which `rescue` doesn't catch.
    test "when the connection pool has stopped", %{org: org} do
      form = form(org, "/x")
      repo = KilnCMS.Repo.get_dynamic_repo()
      {dead, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^dead, _reason}

      # The real repo, but with that process as its pool. This process stands
      # in for the repo's, so the registry forgets it when the test ends.
      meta = %{Ecto.Repo.Registry.lookup(repo) | pid: dead}
      :ok = Ecto.Repo.Registry.associate(self(), nil, meta)
      KilnCMS.Repo.put_dynamic_repo(self())

      try do
        assert {:noproc, _call} = catch_exit(KilnCMS.Repo.query("SELECT 1"))

        log = capture_log(fn -> assert :none == after_submission(form, org) end)
        assert log =~ ":exit"
      after
        KilnCMS.Repo.put_dynamic_repo(repo)
      end
    end

    # `rescue` doesn't catch a throw either. What was thrown isn't logged.
    test "when something throws while it is read", %{org: org} do
      form = form(org, "/x")
      repo = KilnCMS.Repo.get_dynamic_repo()

      meta = %{Ecto.Repo.Registry.lookup(repo) | adapter: ThrowingAdapter}
      :ok = Ecto.Repo.Registry.associate(self(), nil, meta)
      KilnCMS.Repo.put_dynamic_repo(self())

      try do
        assert catch_throw(KilnCMS.Repo.all(CMS.Form)) == "secret-thrown"

        log = capture_log(fn -> assert :none == after_submission(form, org) end)
        assert log =~ ":throw"
        refute log =~ "secret-thrown"
      after
        KilnCMS.Repo.put_dynamic_repo(repo)
      end
    end

    # One limit for the whole check, not one for each read (#3550).
    test "when it takes longer than its limit, at the limit", %{org: org} do
      KilnCMS.Test.RedirectConfig.put_check_timeout(100)

      allow(org, ["https://a.example"])
      form = form(org, "https://a.example/x")

      slow = fn fun ->
        around_reads(:site_form_redirects, fn -> Process.sleep(5_000) end, fn -> :ok end, fun)
      end

      log =
        capture_log(fn ->
          {micros, result} = :timer.tc(fn -> slow.(fn -> after_submission(form, org) end) end)
          assert result == :none
          assert micros < 4_000_000
        end)

      assert log =~ form.id
      assert log =~ ":timeout"
      refute log =~ "a.example"

      # The check runs in a task, and still reads as the actor of the process
      # that asked.
      Forms.with_actor(nil, fn -> assert :none == after_submission(form, org) end)
      assert {:ok, _result} = after_submission(form, org)
    end

    test "has a default limit far above a normal answer" do
      assert Redirect.check_timeout() == 2_000
    end

    test "when the database fails while it is read", %{org: org} do
      allow(org, ["https://a.example"])
      form = form(org, "https://a.example/x")
      assert {:ok, _result} = after_submission(form, org)

      for resource <- [:form, :site_form_redirects] do
        failed = fail_reads(resource, fn -> after_submission(form, org) end)
        assert failed == :none, "#{resource}"
      end

      # Nothing is left broken.
      assert {:ok, _result} = after_submission(form, org)
    end
  end
end
