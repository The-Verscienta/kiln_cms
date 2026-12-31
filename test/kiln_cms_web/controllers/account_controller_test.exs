defmodule KilnCMSWeb.AccountControllerTest do
  @moduledoc """
  Self-service data export (#212): a signed-in user downloads their own profile
  and notification preferences as JSON; anonymous requests are rejected.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Billing
  alias KilnCMS.Newsletter

  @gated hd(KilnCMS.CMS.Audiences.gated())

  @password "password123456"

  defp signed_in_user do
    email = "export-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      name: "Export Me",
      role: :editor
    })

    strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{
          "email" => email,
          "password" => @password
        },
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  test "exports the signed-in user's own data as a JSON download", %{conn: conn} do
    user = signed_in_user()

    conn = conn |> log_in(user) |> get(~p"/editor/account/export.json")

    assert response_content_type(conn, :json)

    assert get_resp_header(conn, "content-disposition") == [
             ~s(attachment; filename="kiln-account-export.json")
           ]

    body = Jason.decode!(response(conn, 200))
    assert body["account"]["name"] == "Export Me"
    assert body["account"]["id"] == user.id
    refute Map.has_key?(body["account"], "hashed_password")
  end

  describe "with several sites (residual 16)" do
    # One person with a membership, a paid tier and a newsletter on each site.
    setup do
      user = signed_in_user()

      Ash.Seed.update!(user, %{
        audiences: [@gated],
        role: :admin,
        notify_on_registration: false,
        notify_on_comment: false
      })

      other = org("export-other")
      default = Accounts.default_org_id()

      for id <- [default, other.id] do
        opts = [authorize?: false, tenant: id]
        unique = "#{System.unique_integer([:positive])}"

        Ash.Seed.seed!(OrgMembership, %{user_id: user.id, organization_id: id, role: :editor})

        tier =
          Billing.create_tier!(
            %{name: "T", slug: "t-#{unique}", audience: @gated, provider_price_id: "p_#{unique}"},
            opts
          )

        Ash.Seed.seed!(Billing.Membership, %{
          org_id: id,
          user_id: user.id,
          tier_id: tier.id,
          status: :active,
          provider_customer_id: "cus_#{id}"
        })

        Newsletter.link_member_subscriber!(user.id, %{email: to_string(user.email)}, opts)
      end

      %{user: user, default: default, other: other}
    end

    defp export(conn, user),
      do: conn |> log_in(user) |> get(~p"/editor/account/export.json") |> response(200)

    @lists ~w(site_memberships memberships newsletter_subscriptions)

    defp sites(json) do
      body = Jason.decode!(json)

      for list <- @lists,
          into: %{},
          do: {list, body[list] |> Enum.map(& &1["org_id"]) |> Enum.sort()}
    end

    test "each site's address gives that site's rows and names no other", ctx do
      other_host = "#{ctx.other.slug}.#{KilnCMSWeb.Tenant.base_host()}"

      for {conn, here, elsewhere} <- [
            {ctx.conn, ctx.default, ctx.other.id},
            {%{ctx.conn | host: other_host}, ctx.other.id, ctx.default}
          ] do
        json = export(conn, ctx.user)
        body = Jason.decode!(json)

        assert sites(json) == Map.new(@lists, &{&1, [here]})
        assert %{"every_site" => false, "org_id" => ^here, "note" => _} = body["covers"]
        assert body["account"]["id"] == ctx.user.id
        refute json =~ elsewhere

        # The rest is one value for every site, so it could tell of another.
        assert Enum.sort(Map.keys(body)) ==
                 ~w(account covers memberships newsletter_subscriptions site_memberships)

        assert Enum.sort(Map.keys(body["account"])) == ~w(email id name)
        assert [%{"role" => "editor"}] = body["site_memberships"]
      end

      refute export(ctx.conn, ctx.user) =~ to_string(ctx.other.name)
      default_name = Accounts.get_organization!(ctx.default, authorize?: false).name
      refute export(%{ctx.conn | host: other_host}, ctx.user) =~ ~s("#{default_name}")
    end

    test "a site's own domain gives that site's rows", ctx do
      domain = "export-#{System.unique_integer([:positive])}.example"
      Ash.Seed.update!(ctx.other, %{custom_domain: domain})
      json = export(%{ctx.conn | host: domain}, ctx.user)
      assert sites(json) == Map.new(@lists, &{&1, [ctx.other.id]})
    end

    test "doesn't say whether there is more", ctx do
      stranger = signed_in_user()

      covers = fn user -> Jason.decode!(export(ctx.conn, user))["covers"] end
      assert covers.(stranger) == covers.(ctx.user)
    end

    @tag :console_host_declared
    test "a console with an origin of its own gives every site's rows", ctx do
      json = export(ctx.conn, ctx.user)
      both = Enum.sort([ctx.default, ctx.other.id])

      assert sites(json) == Map.new(@lists, &{&1, both})
      assert %{"covers" => %{"every_site" => true}, "account" => account} = Jason.decode!(json)
      assert account["audiences"] == [to_string(@gated)]
      assert account["role"] == "admin"
    end

    test "the operator's command in docs/data-flows.md gives every site's rows", ctx do
      json =
        ctx.user.email
        |> to_string()
        |> Accounts.get_user_by_email!(authorize?: false)
        |> Accounts.export_user_data()
        |> Jason.encode!(pretty: true)

      assert sites(json)["site_memberships"] == Enum.sort([ctx.default, ctx.other.id])
    end
  end

  test "a single site gives the whole file", %{conn: conn} do
    body = conn |> log_in(signed_in_user()) |> get(~p"/editor/account/export.json")
    assert %{"every_site" => true} = json_response(body, 200)["covers"]
    assert get_resp_header(body, "cache-control") == ["private, no-store"]
  end

  test "rejects an anonymous request", %{conn: conn} do
    conn = get(conn, ~p"/editor/account/export.json")
    assert conn.status == 401
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
  end
end
