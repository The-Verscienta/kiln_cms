defmodule KilnCMS.CMS.SiteFormRedirectsTest do
  @moduledoc """
  The sites a site's forms may redirect to (#2264): what the list accepts, the
  one form it is stored in, who may read and change it, and what its audit
  events say.

  Every grant has its refusals next to it. A refused read is asserted with
  `authorize_with: :error`, because without it a refused read of this resource
  answers "no row", which would pass for an empty list.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.SiteFormRedirects
  alias KilnCMS.Forms
  alias KilnCMS.Security
  alias KilnCMS.SystemActor

  @moduletag :capture_log

  defp uniq, do: System.unique_integer([:positive])

  defp user(role) do
    Ash.Seed.seed!(Accounts.User, %{
      email: "sfr-#{role}-#{uniq()}@example.com",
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

  defp save(org, origins, actor),
    do: CMS.save_site_form_redirects(%{redirect_origins: origins}, actor: actor, tenant: org)

  defp save!(org, origins, actor) do
    assert {:ok, row} = save(org, origins, actor)
    row
  end

  defp messages(%{errors: errors}), do: Enum.map_join(errors, " ", &Exception.message/1)

  setup do
    org = org("sfr")
    %{org: org, admin: member(org, :admin)}
  end

  describe "the list" do
    test "a site with no row has none, and a saved row defaults to []", %{org: org, admin: admin} do
      assert [] == CMS.list_site_form_redirects!(actor: admin, tenant: org)

      assert {:ok, %{redirect_origins: []}} =
               CMS.save_site_form_redirects(%{}, actor: admin, tenant: org)
    end

    test "saves 16 origins and refuses 17", %{org: org, admin: admin} do
      origins = for n <- 1..17, do: "https://s#{n}.example"

      assert save!(org, Enum.take(origins, 16), admin).redirect_origins ==
               Enum.take(origins, 16)

      assert {:error, %Ash.Error.Invalid{}} = save(org, origins, admin)
    end

    test "an entry may have 253 characters, not 254", %{org: org, admin: admin} do
      # "https://" is 8 characters; DNS labels stop at 63.
      host = fn size ->
        [63, 63, 63, size - 8 - 3 * 64]
        |> Enum.map_join(".", &String.duplicate("a", &1))
      end

      longest = "https://" <> host.(253)
      assert String.length(longest) == 253
      assert save!(org, [longest], admin).redirect_origins == [longest]

      too_long = "https://" <> host.(254)
      assert String.length(too_long) == 254
      assert {:error, %Ash.Error.Invalid{}} = save(org, [too_long], admin)
    end

    test "is stored in one form: lowercase, without the scheme's own port", %{
      org: org,
      admin: admin
    } do
      row =
        save!(
          org,
          [
            "HTTPS://Partner.Example:443",
            "https://other.example:8443",
            "https://xn--exmple-cua.com"
          ],
          admin
        )

      assert row.redirect_origins == [
               "https://partner.example",
               "https://other.example:8443",
               "https://xn--exmple-cua.com"
             ]
    end

    test "refuses a duplicate, however it is spelled", %{org: org, admin: admin} do
      for twin <- ["https://a.example", "https://A.example", "https://a.example:443"] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 save(org, ["https://a.example", twin], admin)

        assert messages(error) =~ "more than once"
      end
    end

    for {label, origin} <- [
          {"a path", "https://a.example/thanks"},
          {"a trailing slash", "https://a.example/"},
          {"a query", "https://a.example?x=1"},
          {"a fragment", "https://a.example#x"},
          {"a wildcard host", "https://*.a.example"},
          {"a bare wildcard", "*"},
          {"a username", "https://user@a.example"},
          {"a username and password", "https://user:pw@a.example"},
          {"a bare @", "https://@a.example"},
          {"an empty port", "https://a.example:"},
          {"port zero", "https://a.example:0"},
          {"a port past 65535", "https://a.example:65536"},
          {"a port with a leading zero", "https://a.example:0443"},
          {"plain HTTP", "http://a.example"},
          {"a websocket", "wss://a.example"},
          {"a plain websocket", "ws://localhost:4000"},
          {"no scheme", "a.example"},
          {"a misspelled scheme", "htps://a.example"},
          {"a missing colon", "https//a.example"},
          {"a trailing dot", "https://a.example."},
          {"an empty label", "https://a..example"},
          {"a name outside ASCII", "https://exämple.com"},
          {"an encoded host", "https://a%2eexample"},
          {"a shorthand IPv4 address", "https://127.1"},
          {"a hexadecimal IPv4 address", "https://0x7f000001"},
          {"a decimal IPv4 address", "https://2130706433"},
          {"an octal IPv4 address", "https://0177.0.0.1"},
          {"a CSP keyword", "'self'"},
          {"a newline", "https://a.example\nhttps://b.example"},
          {"a semicolon", "https://a.example;x"}
        ] do
      @origin origin
      test "refuses #{label}", %{org: org, admin: admin} do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 save(org, ["https://fine.example", @origin], admin)

        assert Enum.any?(error.errors, &(Map.get(&1, :field) == :redirect_origins))
        assert [] == CMS.list_site_form_redirects!(actor: admin, tenant: org)
      end
    end

    test "checks :update the same way", %{org: org, admin: admin} do
      row = save!(org, ["https://a.example"], admin)
      opts = [actor: admin, tenant: org]

      assert {:ok, %{redirect_origins: ["https://b.example"]}} =
               CMS.update_site_form_redirects(
                 row,
                 %{redirect_origins: ["HTTPS://B.example:443"]},
                 opts
               )

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.update_site_form_redirects(
                 row,
                 %{redirect_origins: ["https://*.b.example"]},
                 opts
               )

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.update_site_form_redirects(row, %{redirect_origins: nil}, opts)
    end
  end

  describe "who may use it" do
    test "a site admin reads, saves, updates and resets it", %{org: org, admin: admin} do
      opts = [actor: admin, tenant: org]
      row = save!(org, ["https://a.example"], admin)

      assert [%{id: id}] = CMS.list_site_form_redirects!(opts ++ [authorize_with: :error])
      assert id == row.id
      assert save!(org, ["https://b.example"], admin).id == row.id

      assert {:ok, row} =
               CMS.update_site_form_redirects(row, %{redirect_origins: []}, opts)

      assert :ok = CMS.reset_site_form_redirects(row, opts)
      assert [] == CMS.list_site_form_redirects!(opts)
    end

    test "everyone else is refused every action", %{org: org, admin: admin} do
      row = save!(org, ["https://a.example"], admin)
      other = org("sfr-other")

      refused = [
        anonymous: nil,
        site_editor: member(org, :editor),
        site_viewer: member(org, :viewer),
        # Standing roles with no membership reach only the default org.
        legacy_editor: user(:editor),
        legacy_viewer: user(:viewer),
        other_site_admin: member(other, :admin)
      ]

      for {label, actor} <- refused, do: assert_refused(label, actor, row, org)
      assert_unchanged(org, admin)
    end

    test "an API key is held to its owner's tier here, like every settings resource", %{
      org: org,
      admin: admin
    } do
      row = save!(org, ["https://a.example"], admin)

      for access <- [:read, :draft_write, :read_write],
          role <- [:editor, :viewer] do
        assert_refused({:api_key, role, access}, with_key(member(org, role), access), row, org)
      end

      other_admin = member(org("sfr-key"), :admin)
      assert_refused(:other_site_key, with_key(other_admin, :read_write), row, org)
      assert_unchanged(org, admin)
    end

    # `OrgSettings` decides by the actor's tier and looks at no key, so an
    # admin's own key has that admin's tier. What keeps it out of reach is that
    # this resource has no API: no request a key can authenticate gets here.
    test "an admin's own API key has the admin's tier, and no API reaches this resource", %{
      org: org,
      admin: admin
    } do
      assert {:ok, _row} = save(org, ["https://a.example"], with_key(admin, :read_write))

      extensions = Spark.extensions(SiteFormRedirects)
      refute AshJsonApi.Resource in extensions
      refute AshGraphql.Resource in extensions
    end

    test "the :forms system actor reads it and nothing else", %{org: org, admin: admin} do
      row = save!(org, ["https://a.example"], admin)

      assert [%{redirect_origins: ["https://a.example"]}] =
               CMS.list_site_form_redirects!(
                 actor: Forms.system(),
                 authorize_with: :error,
                 tenant: org.id
               )

      assert_writes_refused(:forms, Forms.system(), row, org)
      assert_unchanged(org, admin)
    end

    test "every other system actor is refused every action", %{org: org, admin: admin} do
      row = save!(org, ["https://a.example"], admin)
      others = KilnCMS.SystemActorGrants.all_subsystems() -- [:forms]
      assert :operator in others

      for subsystem <- others do
        assert_refused(subsystem, SystemActor.new(subsystem), row, org)
      end

      assert_unchanged(org, admin)
    end

    test "a site never sees another site's row", %{org: org, admin: admin} do
      save!(org, ["https://a.example"], admin)
      other = org("sfr-two")
      other_admin = member(other, :admin)

      assert [] == CMS.list_site_form_redirects!(actor: other_admin, tenant: other)

      assert [] ==
               CMS.list_site_form_redirects!(
                 actor: Forms.system(),
                 authorize_with: :error,
                 tenant: other.id
               )

      save!(other, ["https://b.example"], other_admin)
      assert_unchanged(org, admin)
    end
  end

  describe "the audit event" do
    test "each admin write records one, with no origin in it", %{org: org, admin: admin} do
      opts = [actor: admin, tenant: org]
      row = save!(org, ["https://old-secret.example"], admin)

      {:ok, row} =
        CMS.update_site_form_redirects(
          row,
          %{redirect_origins: ["https://new-secret.example"]},
          opts
        )

      :ok = CMS.reset_site_form_redirects(row, opts)

      events =
        [actor: user(:admin), tenant: org.id, page: [limit: 200]]
        |> Security.list_events!()
        |> Map.fetch!(:results)
        |> Enum.filter(&(&1.type == :org_setting_changed))

      assert length(events) == 3

      for event <- events do
        assert event.actor_id == admin.id
        assert event.metadata == %{"setting" => "site_form_redirects"}
        refute inspect(Map.from_struct(event), limit: :infinity) =~ "secret.example"
      end
    end
  end

  defp with_key(user, access) do
    key = struct(Accounts.ApiKey, access: access, user_id: user.id)
    Ash.Resource.set_metadata(user, %{using_api_key?: true, api_key: key})
  end

  defp assert_refused(label, actor, row, org) do
    assert {:error, %Ash.Error.Forbidden{}} =
             CMS.list_site_form_redirects(
               actor: actor,
               authorize?: true,
               authorize_with: :error,
               tenant: org
             ),
           "#{inspect(label)} read the list"

    assert_writes_refused(label, actor, row, org)
  end

  defp assert_writes_refused(label, actor, row, org) do
    opts = [actor: actor, authorize?: true, tenant: org]
    attrs = %{redirect_origins: ["https://refused.example"]}

    assert {:error, %Ash.Error.Forbidden{}} = CMS.save_site_form_redirects(attrs, opts),
           "#{inspect(label)} saved the list"

    assert {:error, %Ash.Error.Forbidden{}} = CMS.update_site_form_redirects(row, attrs, opts),
           "#{inspect(label)} updated the list"

    assert {:error, %Ash.Error.Forbidden{}} = CMS.reset_site_form_redirects(row, opts),
           "#{inspect(label)} reset the list"
  end

  defp assert_unchanged(org, admin) do
    assert [%SiteFormRedirects{redirect_origins: ["https://a.example"]}] =
             CMS.list_site_form_redirects!(actor: admin, tenant: org)
  end
end
