defmodule KilnCMS.Newsletter.SubscriberAdminListStrictTest do
  @moduledoc """
  The console's subscriber list (`Subscriber :admin_list`, #3008) under strict
  tenancy (#419, the production default): it lists one site's subscribers,
  and a call with no site is refused rather than answered from every site.

  The main suite compiles fail-open, where a tenant-less read would quietly
  resolve the default org, so this runs on the strict CI leg only.
  """
  use KilnCMS.DataCase, async: true

  @moduletag :strict_tenancy

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Newsletter

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "nl-list-strict-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  test "lists the given site's subscribers and no other's" do
    admin = admin()
    here = org("nl-list-strict-a").id
    there = org("nl-list-strict-b").id
    Newsletter.subscribe!(%{email: "here@example.com"}, actor: admin, tenant: here)
    Newsletter.subscribe!(%{email: "there@example.com"}, actor: admin, tenant: there)

    assert %{results: [subscriber]} =
             Newsletter.search_subscribers!(nil, actor: admin, tenant: here, page: [limit: 50])

    assert to_string(subscriber.email) == "here@example.com"
    assert subscriber.org_id == here
  end

  test "a call with no site is refused" do
    assert {:error, _error} =
             Newsletter.search_subscribers(nil, actor: admin(), page: [limit: 50])
  end
end
