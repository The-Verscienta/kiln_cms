defmodule KilnCMS.Forms.RedirectSaveTest do
  @moduledoc """
  What a form's redirect may be saved as (#2264): the site's list, the form's
  own site and whose `Organization` says what that is, and who can learn
  anything from a refusal.

  `async: false`: `:public_base_url` and `allow_local_http` are application
  config, and these tests change both.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.OrgFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Forms
  alias KilnCMS.Forms.Redirect
  alias KilnCMS.SystemActor

  @moduletag :capture_log

  setup do
    put_env(:public_base_url, "https://main.example")

    org = org("rsave", custom_domain: "own-#{uniq()}.example")
    admin = member(org, :admin)
    %{org: org, admin: admin, own: "https://" <> org.custom_domain}
  end

  defp uniq, do: System.unique_integer([:positive])

  defp put_env(key, value) do
    previous = Application.fetch_env(:kiln_cms, key)
    Application.put_env(:kiln_cms, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:kiln_cms, key, value)
        :error -> Application.delete_env(:kiln_cms, key)
      end
    end)
  end

  defp user(role) do
    Ash.Seed.seed!(Accounts.User, %{
      email: "rsave-#{role}-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp member(org, role) do
    user = user(:viewer)

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: org.id,
      user_id: user.id,
      role: role
    })

    user
  end

  defp create(url, admin, tenant, attrs \\ %{}) do
    CMS.create_form(
      Map.merge(%{name: "Contact", slug: "rsave-#{uniq()}", redirect_url: url}, attrs),
      actor: admin,
      tenant: tenant
    )
  end

  defp allow!(org, origins, admin),
    do: CMS.save_site_form_redirects!(%{redirect_origins: origins}, actor: admin, tenant: org)

  # The refusal's reason, from the one error it must be.
  defp refused(result) do
    assert {:error, %Ash.Error.Invalid{errors: [%{field: :redirect_url} = error]}} = result
    error.vars[:reason]
  end

  # How many times this process read an `Organization` during `fun`.
  defp organization_reads(fun) do
    id = {__MODULE__, make_ref()}
    event = [:ash, :accounts, :read, :start]
    :ok = :telemetry.attach(id, event, &__MODULE__.note_read/4, {self(), id})

    try do
      fun.()
    after
      :telemetry.detach(id)
    end

    count_reads(id, 0)
  end

  @doc false
  def note_read(_event, _measurements, metadata, {pid, id}) do
    if pid == self() and metadata.resource_short_name == :organization, do: send(pid, id)
  end

  defp count_reads(id, count) do
    receive do
      ^id -> count_reads(id, count + 1)
    after
      0 -> count
    end
  end

  describe "a path" do
    test "is saved as typed, trimmed, with no organization or list read", %{
      org: org,
      admin: admin,
      own: own
    } do
      # With a raw id for a tenant, anything that needs the organization has
      # to read it.
      reads =
        organization_reads(fn ->
          # Any read of the list would be refused.
          Forms.with_actor(nil, fn ->
            assert {:ok, form} = create("  /thanks?x=1#y ", admin, org.id)
            assert form.redirect_url == "/thanks?x=1#y"
          end)
        end)

      # The same save with no redirect, and with one that does need it.
      assert reads == organization_reads(fn -> assert {:ok, _} = create(nil, admin, org.id) end)
      assert organization_reads(fn -> create(own <> "/thanks", admin, org.id) end) > reads
    end

    test "blank is no redirect", %{org: org, admin: admin} do
      for blank <- [nil, "", "   "] do
        assert {:ok, %{redirect_url: nil}} = create(blank, admin, org)
      end
    end

    test "isn't the form's own address, by the slug being saved", %{org: org, admin: admin} do
      slug = "rsave-own-#{uniq()}"

      for path <- ["/forms/#{slug}", "/en/forms/#{slug}?x=1", "/api/forms/#{slug}"] do
        assert :own_form == refused(create(path, admin, org, %{slug: slug}))
      end

      assert {:ok, form} = create("/forms/other", admin, org, %{slug: slug})

      # Both change in one save: the new slug is the one that counts.
      assert :own_form ==
               refused(
                 CMS.update_form(form, %{slug: slug <> "-b", redirect_url: "/forms/#{slug}-b"},
                   actor: admin,
                   tenant: org
                 )
               )
    end

    test "is refused with the reason when it isn't safe", %{org: org, admin: admin} do
      for value <- ["//evil.example", "/\\evil.example", "/a/../b", "/%2Fx", "thanks", "#x"] do
        assert :invalid == refused(create(value, admin, org))
      end

      too_long = "/" <> String.duplicate("a", KilnCMS.Limits.url())
      assert {:error, %Ash.Error.Invalid{}} = create(too_long, admin, org)
    end
  end

  describe "another site's address" do
    test "needs its exact origin on this site's list", %{org: org, admin: admin} do
      assert :origin_not_allowed == refused(create("https://a.example/x", admin, org))

      allow!(org, ["https://a.example", "https://b.example:8443"], admin)

      assert {:ok, %{redirect_url: "https://a.example/X?y=1#z"}} =
               create("HTTPS://A.example:443/X?y=1#z", admin, org)

      assert {:ok, _form} = create("https://b.example:8443/x", admin, org)

      for other <- [
            "https://a.example:8443/x",
            "https://b.example/x",
            "https://b.example:443/x",
            "https://b.example:84430/x",
            "https://sub.a.example/x",
            "https://a.example.evil.example/x",
            "https://evil-a.example/x",
            "https://xa.example/x",
            "https://a.exampl/x",
            "https://example/x"
          ] do
        assert refused(create(other, admin, org)) in [:origin_not_allowed, :invalid], other
      end

      assert :https_required == refused(create("http://a.example/x", admin, org))
      assert :invalid == refused(create("https://a.example@evil.example/x", admin, org))
    end

    test "isn't allowed by another site's list", %{org: org, admin: admin} do
      other = org("rsave-other")
      allow!(other, ["https://a.example"], member(other, :admin))

      assert :origin_not_allowed == refused(create("https://a.example/x", admin, org))
    end

    test "a listed wildcard that got past the save allows nothing", %{org: org, admin: admin} do
      Ash.Seed.seed!(CMS.SiteFormRedirects, %{
        org_id: org.id,
        redirect_origins: ["https://*.a.example", "https://a.example/", "*"]
      })

      for value <- ["https://x.a.example/x", "https://a.example/x"] do
        assert :origin_not_allowed == refused(create(value, admin, org))
      end
    end

    test "is refused while the list can't be read, whatever the list says", %{
      org: org,
      admin: admin
    } do
      allow!(org, ["https://a.example"], admin)

      for actor <- [nil, SystemActor.new(:operator)] do
        Forms.with_actor(actor, fn ->
          assert :origins_unavailable == refused(create("https://a.example/x", admin, org))
        end)
      end
    end
  end

  describe "the form's own site" do
    test "becomes a path, and needs no listing or list", %{org: org, admin: admin, own: own} do
      Forms.with_actor(nil, fn ->
        assert {:ok, %{redirect_url: "/thanks?x=1#y"}} =
                 create(own <> "/thanks?x=1#y", admin, org)

        assert {:ok, %{redirect_url: "/"}} = create(own, admin, org)
        assert {:ok, %{redirect_url: "/?x=1"}} = create(own <> ":443?x=1", admin, org)
        assert {:ok, %{redirect_url: "/x"}} = create(String.upcase(own) <> "/x", admin, org)
      end)
    end

    test "is checked again as a path", %{org: org, admin: admin, own: own} do
      slug = "rsave-again-#{uniq()}"
      # Listed too: its own site's rules still decide.
      allow!(org, [own], admin)

      assert :invalid == refused(create(own <> "//other", admin, org))
      assert :invalid == refused(create(own <> "//evil.example/x", admin, org))
      assert :own_form == refused(create(own <> "/forms/" <> slug, admin, org, %{slug: slug}))
    end

    test "needs the same scheme, host and port", %{org: org, admin: admin, own: own} do
      for other <- [
            own <> ":8443/x",
            own <> ".evil.example/x",
            String.replace(own, "https://", "https://x") <> "/x"
          ] do
        assert :origin_not_allowed == refused(create(other, admin, org)), other
      end

      assert :https_required ==
               refused(create(String.replace(own, "https", "http") <> "/x", admin, org))
    end

    test "with a tenant id, the organization is read as the person saving", %{
      org: org,
      admin: admin,
      own: own
    } do
      assert {:ok, %{redirect_url: "/x"}} = create(own <> "/x", admin, org.id)
      assert {:ok, %{redirect_url: "/x"}} = create(own <> "/x", user(:admin), org.id)
    end

    # `base_url/1` answers the main site's address for an id it can't look up.
    test "the main site's address is never taken for it", %{org: org, admin: admin} do
      for tenant <- [org, org.id] do
        assert :origin_not_allowed == refused(create("https://main.example/x", admin, tenant))
      end
    end

    test "with an organization that can't be read, only it is refused", %{
      org: org,
      admin: admin,
      own: own
    } do
      allow!(org, ["https://a.example"], admin)
      save = &Redirect.for_save(&1, Keyword.merge([org_id: org.id, slug: "x"], &2))

      for opts <- [
            [tenant: org.id, actor: nil],
            [tenant: nil, actor: nil],
            # The pipeline's own actor has no access to `Organization`.
            [tenant: org.id, actor: Forms.system()],
            [tenant: org.id, actor: member(org("rsave-nobody"), :admin)],
            # Another site's organization, which isn't looked up again.
            [tenant: org("rsave-wrong"), actor: admin]
          ] do
        assert {:error, :origin_not_allowed} = save.(own <> "/x", opts)
        assert {:error, :origin_not_allowed} = save.("https://main.example/x", opts)
        assert {:ok, "https://a.example/x"} = save.("https://a.example/x", opts)
        assert {:ok, "/x"} = save.("/x", opts)
      end
    end

    test "another site's struct can't lend its address", %{org: org, admin: admin} do
      wrong = org("rsave-lend", custom_domain: "lend-#{uniq()}.example")

      assert {:error, :origin_not_allowed} =
               Redirect.for_save("https://#{wrong.custom_domain}/x",
                 org_id: org.id,
                 slug: "x",
                 tenant: wrong,
                 actor: admin
               )
    end

    test "the system actors that can't read Organization still can't", %{org: org} do
      assert {:error, _refused} =
               Accounts.get_organization(org.id,
                 actor: Forms.system(),
                 authorize?: true,
                 authorize_with: :error
               )
    end
  end

  describe "saving something else" do
    setup %{org: org, admin: admin} do
      allow!(org, ["https://a.example"], admin)
      {:ok, form} = create("https://a.example/x", admin, org)
      allow!(org, [], admin)
      %{form: form, opts: [actor: admin, tenant: org]}
    end

    test "keeps a redirect whose site has been removed", %{form: form, opts: opts} do
      for attrs <- [
            %{name: "Renamed"},
            # The Confirmations tab sends every field it shows.
            %{success_message: "Thanks", redirect_url: form.redirect_url},
            %{slug: "rsave-moved-#{uniq()}"}
          ] do
        assert {:ok, %{redirect_url: "https://a.example/x"}} = CMS.update_form(form, attrs, opts)
      end

      Forms.with_actor(nil, fn ->
        assert {:ok, %{redirect_url: "https://a.example/x"}} =
                 CMS.update_form(form, %{name: "Again"}, opts)
      end)
    end

    test "a changed one is checked, and nil clears it", %{form: form, opts: opts} do
      assert :origin_not_allowed ==
               refused(CMS.update_form(form, %{redirect_url: "https://a.example/y"}, opts))

      Forms.with_actor(nil, fn ->
        assert {:ok, %{redirect_url: nil}} = CMS.update_form(form, %{redirect_url: nil}, opts)
      end)

      assert {:ok, %{redirect_url: nil}} = CMS.update_form(form, %{redirect_url: ""}, opts)
    end
  end

  describe "who learns anything from a refusal" do
    # Ash answers an invalid change before it authorizes the caller, so a list
    # checked while the change is being built would tell anyone which sites
    # are on it.
    test "someone who may not edit forms gets the same answer for every site", %{
      org: org,
      admin: admin,
      own: own
    } do
      allow!(org, ["https://a.example"], admin)
      {:ok, form} = create(nil, admin, org)

      for actor <- [nil, member(org, :editor), member(org, :viewer), Forms.system()],
          url <- ["https://a.example/x", "https://unlisted.example/x", own <> "/x"] do
        assert {:error, %Ash.Error.Forbidden{}} = create(url, actor, org)

        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.update_form(form, %{redirect_url: url},
                   actor: actor,
                   authorize?: true,
                   tenant: org
                 )
      end
    end
  end

  describe "plain HTTP" do
    test "is never allowed to this machine outside development", %{org: org, admin: admin} do
      put_env(Redirect, allow_local_http: false)

      for url <- ["http://localhost:4000", "http://127.0.0.1:4000", "http://[::1]:4000"] do
        assert :https_required == refused(create(url <> "/x", admin, org))
        assert :error == Redirect.origin(url)
      end

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.save_site_form_redirects(%{redirect_origins: ["http://localhost:4000"]},
                 actor: admin,
                 tenant: org
               )

      # What an older config let in allows nothing now.
      Ash.Seed.seed!(CMS.SiteFormRedirects, %{
        org_id: org.id,
        redirect_origins: ["http://localhost:4000"]
      })

      assert :origin_not_allowed == refused(create("https://localhost:4000/x", admin, org))
    end
  end
end
