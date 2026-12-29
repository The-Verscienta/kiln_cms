defmodule KilnCMS.CMS.BustContentCacheClusterTest do
  @moduledoc """
  A content write busts its delivery cache on every node, not only the one
  that took it.

  `Cache.bust/3` drops a record's keys through `FillGuard.bust/2`, which is
  this node's cache alone. `BustContentCache` used it for every write that
  touches published state, so on a cluster an unpublish, a trash or an
  audience change reached one node, and the others went on serving the old
  anonymous HTML (the `published:payload` shape `ContentController` reads)
  until the hour's TTL, a page just made member-only included.

  As in `KilnCMS.Cache.ClusterBustTest`, there is no second node here: the
  test listens on `ClusterBust`'s topic, which is what every other node's
  subscriber hears.

  A re-fire wave that no withdrawal started keeps the node-local bust on
  purpose (see `Cache.bust/3`), and the last test holds it there.
  `KilnCMS.Firing.RefireWithdrawalBustTest` covers the wave that does not.
  """
  # async: false — the shared, app-wide content cache and the cluster topic.
  use KilnCMS.DataCase, async: false

  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.Cache
  alias KilnCMS.Cache.ClusterBust
  alias KilnCMS.CMS
  alias KilnCMS.Firing.RefireWorker

  setup do
    Cache.bust_published()

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "bccc-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{admin: admin}
  end

  defp live_page(admin) do
    %{title: "Live", slug: "bccc-#{System.unique_integer([:positive])}"}
    |> CMS.create_page!(actor: admin)
    |> CMS.publish_page!(actor: admin)
  end

  defp payload_key(page), do: "published:payload:#{page.org_id}:page:en:#{page.slug}"
  defp record_key(page), do: "published:record:#{page.org_id}:page:en:#{page.slug}"

  defp listen, do: Phoenix.PubSub.subscribe(KilnCMS.PubSub, ClusterBust.topic())

  # Every key this process heard in a `{:bust_keys, _}` until `wanted` are all
  # in, or the time runs out. Other tests' busts can be on the topic too, so
  # this collects rather than matching the first message.
  defp heard(wanted, timeout \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    collect(MapSet.new(), MapSet.new(wanted), deadline)
  end

  defp collect(seen, wanted, deadline) do
    if MapSet.subset?(wanted, seen) do
      seen
    else
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {:bust_keys, keys} -> collect(MapSet.union(seen, MapSet.new(keys)), wanted, deadline)
      after
        remaining -> seen
      end
    end
  end

  defp assert_broadcast(page) do
    wanted = [payload_key(page), record_key(page), Cache.sitemap_key(page.org_id)]
    seen = heard(wanted)

    for key <- wanted,
        do: assert(key in seen, "#{key} was not broadcast; heard #{inspect(seen)}")
  end

  for action <- [:unpublish_page!, :archive_page!] do
    test "#{action} from a copy that predates a rename drops the live address", %{admin: admin} do
      stale = live_page(admin)
      live = CMS.update_page!(stale, %{slug: stale.slug <> "-new"}, actor: admin)
      listen()

      gone = apply(CMS, unquote(action), [stale, %{}, [actor: admin]])

      assert_broadcast(live)
      assert gone.slug == live.slug
      assert CMS.get_page!(live.id, authorize?: false).slug == live.slug
    end
  end

  # The feeds of the language it was live in: a held change of language lands in
  # the row as it leaves, and names other feeds.
  test "an unpublish with a held language busts the live language's feeds", %{admin: admin} do
    page =
      %{title: "En direct", slug: "bccc-#{System.unique_integer([:positive])}", locale: "fr"}
      |> CMS.create_page!(actor: admin)
      |> CMS.publish_page!(actor: admin)
      |> CMS.save_page_working_copy!(%{fields: %{"locale" => "es"}}, actor: admin)

    key = Cache.feed_key(page.org_id, "page/locale/fr", :atom)

    listen()
    CMS.unpublish_page!(page, %{}, actor: admin)

    assert key in heard([key])
  end

  test "an unpublish tells every node to drop the page", %{admin: admin} do
    page = live_page(admin)
    listen()

    CMS.unpublish_page!(page, %{}, actor: admin)

    assert_broadcast(page)
  end

  test "a trash tells every node to drop the page", %{admin: admin} do
    page = live_page(admin)
    listen()

    CMS.destroy_page!(page, actor: admin)

    assert_broadcast(page)
  end

  test "gating a live page tells every node to drop its anonymous HTML", %{admin: admin} do
    page = live_page(admin)
    listen()

    CMS.update_page!(page, %{audience: :member}, actor: admin)

    assert_broadcast(page)
  end

  test "a re-fire in an ordinary wave busts this node only", %{admin: admin} do
    page = live_page(admin)
    KilnCMS.DataCase.drain_oban()

    Cachex.put(Cache.cache_name(), payload_key(page), :stale)
    listen()

    assert :ok =
             perform_job(RefireWorker, %{
               "org_id" => page.org_id,
               "type" => "page",
               "id" => page.id,
               "visited" => ["page:origin"],
               "through" => nil,
               "withdrawal" => false
             })

    # The wave did bust here...
    assert {:ok, nil} = Cachex.get(Cache.cache_name(), payload_key(page))
    # ...and sent nothing to the other nodes.
    refute payload_key(page) in heard([payload_key(page)], 200)
  end
end
