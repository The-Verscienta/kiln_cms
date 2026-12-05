defmodule KilnCMS.Newsletter.SubscriberAdminListTest do
  @moduledoc """
  `Subscriber :admin_list` (#3008), the console's searchable, keyset-paged
  subscriber list: who may read it, what a search matches, and that the pages
  add up to the whole list of one site and nothing from another.

  The action is admin-only by the resource's blanket policy, with no grant of
  its own: the newsletter system actor reaches only the actions that policy
  names, so it is refused here like every person below admin.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Newsletter

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "nl-admin-list-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp subscribe!(email, admin, tenant),
    do: Newsletter.subscribe!(%{email: email}, actor: admin, tenant: tenant)

  # One page, as the console asks for it: without `page:` the action returns a
  # plain list.
  defp search!(query, actor, tenant, page \\ []),
    do:
      Newsletter.search_subscribers!(query,
        actor: actor,
        tenant: tenant,
        page: Keyword.put_new(page, :limit, 50)
      )

  defp emails(subscribers), do: subscribers |> Enum.map(&to_string(&1.email)) |> Enum.sort()

  setup do
    %{admin: user(:admin), tenant: KilnCMS.Accounts.default_org_id()}
  end

  describe "search" do
    test "matches a substring of the address, in any case",
         %{admin: admin, tenant: tenant} do
      subscribe!("Alice.Walker@Example.com", admin, tenant)
      subscribe!("bob@example.com", admin, tenant)

      for query <- ["walker", "ALICE", "e.wAlK"] do
        assert %{results: results} = search!(query, admin, tenant)

        assert emails(results) == ["Alice.Walker@Example.com"]
      end
    end

    test "a blank or absent query lists everyone", %{admin: admin, tenant: tenant} do
      subscribe!("one@example.com", admin, tenant)
      subscribe!("two@example.com", admin, tenant)

      for query <- [nil, "", "   "] do
        assert %{results: results} = search!(query, admin, tenant)

        assert emails(results) == ["one@example.com", "two@example.com"]
      end
    end

    test "a query that matches nobody returns nothing", %{admin: admin, tenant: tenant} do
      subscribe!("one@example.com", admin, tenant)

      assert %{results: [], more?: false} = search!("nobody", admin, tenant)
    end

    test "a query longer than an address can be is refused", %{admin: admin, tenant: tenant} do
      assert {:error, %Ash.Error.Invalid{}} =
               Newsletter.search_subscribers(String.duplicate("a", 256),
                 actor: admin,
                 tenant: tenant
               )
    end
  end

  describe "paging" do
    test "returns 50, then the rest, newest first, with no row twice",
         %{admin: admin, tenant: tenant} do
      for n <- 1..60, do: subscribe!("page-#{n}@example.com", admin, tenant)

      first = search!(nil, admin, tenant)
      assert length(first.results) == 50
      assert first.more?

      last = List.last(first.results)

      second = search!(nil, admin, tenant, after: last.__metadata__.keyset)

      assert length(second.results) == 10
      refute second.more?

      all = first.results ++ second.results
      assert all |> Enum.map(& &1.id) |> Enum.uniq() |> length() == 60

      assert Enum.map(all, & &1.inserted_at) ==
               Enum.sort(Enum.map(all, & &1.inserted_at), {:desc, DateTime})
    end

    test "another site's subscribers are never listed", %{admin: admin, tenant: tenant} do
      other = org("nl-admin-list").id
      subscribe!("here@example.com", admin, tenant)

      Newsletter.subscribe!(%{email: "there@example.com"}, authorize?: false, tenant: other)

      assert %{results: results} = search!(nil, admin, tenant)
      assert emails(results) == ["here@example.com"]
      assert %{results: []} = search!("there", admin, tenant)
    end
  end

  describe "authorization" do
    # A refused read is filtered, not raised: it answers no rows even though one
    # exists. `authorize_with: :error` turns the same refusal into a Forbidden,
    # which is what tells it apart from an empty site.
    setup %{admin: admin, tenant: tenant} do
      subscribe!("listed@example.com", admin, tenant)
      :ok
    end

    defp assert_refused(actor, tenant) do
      assert {:ok, %{results: []}} =
               Newsletter.search_subscribers(nil, actor: actor, tenant: tenant, page: [limit: 50])

      assert {:error, %Ash.Error.Forbidden{}} =
               Newsletter.search_subscribers(nil,
                 actor: actor,
                 tenant: tenant,
                 authorize_with: :error
               )
    end

    test "an admin is admitted", %{admin: admin, tenant: tenant} do
      assert %{results: [_listed]} = search!(nil, admin, tenant)
    end

    for role <- [:editor, :viewer] do
      test "a #{role} is refused", %{tenant: tenant} do
        assert_refused(user(unquote(role)), tenant)
      end
    end

    test "no actor is refused", %{tenant: tenant} do
      assert_refused(nil, tenant)
    end

    test "the newsletter system actor is refused", %{tenant: tenant} do
      assert_refused(Newsletter.system(), tenant)
    end
  end
end
