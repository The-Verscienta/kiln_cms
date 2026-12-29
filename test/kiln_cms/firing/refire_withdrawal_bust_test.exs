defmodule KilnCMS.Firing.RefireWithdrawalBustTest do
  @moduledoc """
  A wave started by withdrawing a document drops the cached page of everything
  embedding it on every node, not only on the node that runs the re-fire.

  A page's cached HTML payload carries the body of each fragment it embeds,
  under the page's own key. When the fragment is unpublished, trashed, expires
  or is limited to fewer readers, its own write busts the fragment's key
  everywhere, and the pages embedding it are re-fired by
  `KilnCMS.Firing.RefireWorker`. That worker busted with `Cache.bust/3`, which
  is one node's cache, so every other node went on serving the page with the
  withdrawn body until the hour's TTL.

  The fragments here hold a picture with no alternative text on purpose. A
  fragment with words in it changes its host's `search_text` when it goes, and
  the fire's own `:reindex_search_text` write then busts the host everywhere
  as a side effect. One without words reaches no such write.

  As in `KilnCMS.CMS.BustContentCacheClusterTest`, there is no second node
  here: the test listens on `ClusterBust`'s topic, which is what every other
  node's subscriber hears.
  """
  # async: false — the shared, app-wide content cache and the cluster topic.
  use KilnCMS.DataCase, async: false

  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.Cache
  alias KilnCMS.Cache.ClusterBust
  alias KilnCMS.CMS
  alias KilnCMS.Firing.{FireWorker, RefireWorker}

  setup do
    Cache.bust_published()

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "rwb-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{admin: admin}
  end

  defp slug, do: "rwb-#{System.unique_integer([:positive])}"
  defp drain, do: KilnCMS.DataCase.drain_oban()

  defp picture(name \\ "withdrawn"),
    do: %{"_type" => "image", "url" => "https://example.test/#{name}.png"}

  defp fragment_block(record, type \\ "page"),
    do: %{"_type" => "fragment", "ref" => %{"type" => type, "id" => record.id}}

  defp live_page(admin, attrs) do
    %{title: "P", slug: slug()}
    |> Map.merge(attrs)
    |> CMS.create_page!(actor: admin)
    |> CMS.publish_page!(%{}, actor: admin)
  end

  defp live_post(admin, attrs) do
    %{title: "P", slug: slug()}
    |> Map.merge(attrs)
    |> CMS.create_post!(actor: admin)
    |> CMS.publish_post!(%{}, actor: admin)
  end

  # A published fragment and a published page embedding it, both fired, with
  # the page's payload cached on this node.
  defp embedded(admin, fragment) do
    host = live_page(admin, %{blocks: [fragment_block(fragment, type_name(fragment))]})
    drain()
    Cachex.put(Cache.cache_name(), payload_key(host), :stale)
    host
  end

  defp type_name(%CMS.Post{}), do: "post"
  defp type_name(_page), do: "page"

  defp payload_key(page), do: "published:payload:#{page.org_id}:page:en:#{page.slug}"
  defp record_key(page), do: "published:record:#{page.org_id}:page:en:#{page.slug}"

  defp listen, do: Phoenix.PubSub.subscribe(KilnCMS.PubSub, ClusterBust.topic())

  # Every key this process heard in a `{:bust_keys, _}` until `wanted` are all
  # in, or the time runs out. Other busts can be on the topic too, so this
  # collects rather than matching the first message.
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
    wanted = [payload_key(page), record_key(page)]
    seen = heard(wanted)

    for key <- wanted,
        do: assert(key in seen, "#{key} was not broadcast; heard #{inspect(seen)}")
  end

  defp refute_broadcast(page) do
    refute payload_key(page) in heard([payload_key(page)], 200)
  end

  defp assert_dropped_here(page),
    do: assert({:ok, nil} = Cachex.get(Cache.cache_name(), payload_key(page)))

  defp refire_args(page, extra) do
    Map.merge(
      %{
        "org_id" => page.org_id,
        "type" => "page",
        "id" => page.id,
        "visited" => ["page:origin"],
        "through" => nil
      },
      extra
    )
  end

  defp refires_of(page) do
    Enum.filter(all_enqueued(worker: RefireWorker), &(&1.args["id"] == page.id))
  end

  describe "withdrawing a fragment tells every node to drop the pages embedding it" do
    for {label, action} <- [
          {"an unpublish", :unpublish_page!},
          {"an archive", :archive_page!}
        ] do
      test label, %{admin: admin} do
        shared = live_page(admin, %{blocks: [picture()]})
        host = embedded(admin, shared)
        listen()

        apply(CMS, unquote(action), [shared, %{}, [actor: admin]])
        drain()

        assert_broadcast(host)
        assert_dropped_here(host)
      end
    end

    test "a trash", %{admin: admin} do
      shared = live_page(admin, %{blocks: [picture()]})
      host = embedded(admin, shared)
      listen()

      CMS.destroy_page!(shared, actor: admin)
      drain()

      assert_broadcast(host)
    end

    for {label, action, expiry} <- [
          {"a scheduled unpublish", :unpublish_scheduled_post!, :unpublish},
          {"a scheduled archive", :archive_scheduled_post!, :archive}
        ] do
      test label, %{admin: admin} do
        shared =
          live_post(admin, %{
            blocks: [picture()],
            expiry_action: unquote(expiry),
            unpublish_at: DateTime.add(DateTime.utc_now(), -1, :day)
          })

        host = embedded(admin, shared)
        listen()

        # The scheduler's own call: no request actor.
        apply(CMS, unquote(action), [shared, %{}, [authorize?: false]])
        drain()

        assert_broadcast(host)
      end
    end

    test "limiting it to members", %{admin: admin} do
      shared = live_page(admin, %{blocks: [picture()]})
      host = embedded(admin, shared)
      listen()

      CMS.update_page!(shared, %{audience: :member}, actor: admin)
      drain()

      assert_broadcast(host)
    end

    test "locking it behind a passphrase", %{admin: admin} do
      shared = live_page(admin, %{blocks: [picture()]})
      host = embedded(admin, shared)
      listen()

      CMS.update_page!(shared, %{access_password: "shared secret"}, actor: admin)
      drain()

      assert_broadcast(host)
    end

    test "through a fragment that embeds it", %{admin: admin} do
      inner = live_page(admin, %{blocks: [picture()]})
      outer = live_page(admin, %{blocks: [fragment_block(inner)]})
      drain()
      host = embedded(admin, outer)
      listen()

      CMS.unpublish_page!(inner, %{}, actor: admin)
      drain()

      assert_broadcast(host)
    end
  end

  # A host two levels up is reached twice when another fire of the document
  # between them gets in first: by that fire's ordinary wave, which re-fires
  # it and busts here, and by the withdrawal's wave, which arrives passing
  # through a document it found unchanged. A public host sees no more of an
  # unchanged subtree than the document below it, so that job fires nothing;
  # it is still the only one that may tell the other nodes.
  describe "a withdrawal passing through an unchanged document still reaches every node" do
    defp nested(admin) do
      shared = live_page(admin, %{blocks: [picture()]})
      middle = live_page(admin, %{blocks: [fragment_block(shared)]})
      drain()
      {shared, middle, embedded(admin, middle)}
    end

    test "an edit queued before a narrowed audience, two levels down", %{admin: admin} do
      {shared, _middle, host} = nested(admin)

      edited = CMS.update_page!(shared, %{blocks: [picture("replaced")]}, actor: admin)
      CMS.update_page!(edited, %{audience: :member}, actor: admin)

      listen()
      drain()

      assert_broadcast(host)
      assert_dropped_here(host)
    end

    test "an unpublish, with a fire of the document in between getting in first",
         %{admin: admin} do
      {shared, middle, host} = nested(admin)

      CMS.unpublish_page!(shared, %{}, actor: admin)

      # A sweep, a read miss or an edit of `middle`, run before the wave's own
      # re-fire of it.
      assert :ok =
               perform_job(FireWorker, %{
                 "org_id" => middle.org_id,
                 "type" => "page",
                 "id" => middle.id
               })

      listen()
      drain()

      assert_broadcast(host)
      assert_dropped_here(host)
    end

    test "the job that fires nothing passes the withdrawal on, still passing through",
         %{admin: admin} do
      {_shared, middle, host} = nested(admin)
      listen()

      assert :ok =
               perform_job(
                 RefireWorker,
                 refire_args(middle, %{"through" => [], "withdrawal" => true})
               )

      assert_broadcast(middle)
      assert [%{args: %{"withdrawal" => true, "through" => []}}] = refires_of(host)
    end

    test "an ordinary wave passing through still ends there", %{admin: admin} do
      {_shared, middle, host} = nested(admin)
      listen()

      assert :ok =
               perform_job(
                 RefireWorker,
                 refire_args(middle, %{"through" => [], "withdrawal" => false})
               )

      refute_broadcast(middle)
      assert [] = refires_of(host)
    end
  end

  describe "an ordinary wave stays on this node" do
    test "an edit of a published fragment", %{admin: admin} do
      shared = live_page(admin, %{blocks: [picture()]})
      host = embedded(admin, shared)
      listen()

      CMS.update_page!(shared, %{blocks: [picture("replaced")]}, actor: admin)
      drain()

      # The wave did reach the host here...
      assert_dropped_here(host)
      # ...and sent nothing about it to the other nodes.
      refute_broadcast(host)
    end

    test "opening a members' fragment to everyone", %{admin: admin} do
      shared = live_page(admin, %{blocks: [picture()], audience: :member})
      host = embedded(admin, shared)
      listen()

      CMS.update_page!(shared, %{audience: :public}, actor: admin)
      drain()

      assert_dropped_here(host)
      refute_broadcast(host)
    end

    test "a re-fire job marked as no withdrawal", %{admin: admin} do
      host = live_page(admin, %{})
      drain()
      Cachex.put(Cache.cache_name(), payload_key(host), :stale)
      listen()

      assert :ok = perform_job(RefireWorker, refire_args(host, %{"withdrawal" => false}))

      assert_dropped_here(host)
      refute_broadcast(host)
    end
  end

  describe "the reason travels with the wave" do
    # Rewrite a stored body so the next fire of `id` produces something else.
    defp make_stale(id) do
      from(a in "published_artifacts",
        where: a.document_id == type(^id, Ecto.UUID) and a.surface == "json",
        update: [set: [body: type(^%{"stale" => true}, :map)]]
      )
      |> KilnCMS.Repo.update_all([])
    end

    for {label, stale?} <- [{"a changed document", true}, {"an unchanged document", false}] do
      test "#{label} passes a withdrawal on to its own referrers", %{admin: admin} do
        inner = live_page(admin, %{})
        outer = live_page(admin, %{blocks: [fragment_block(inner)]})
        drain()
        if unquote(stale?), do: make_stale(inner.id)

        assert :ok = perform_job(RefireWorker, refire_args(inner, %{"withdrawal" => true}))

        assert [%{args: %{"withdrawal" => true}}] = refires_of(outer)
      end

      test "#{label} passes an ordinary wave on as ordinary", %{admin: admin} do
        inner = live_page(admin, %{})
        outer = live_page(admin, %{blocks: [fragment_block(inner)]})
        drain()
        if unquote(stale?), do: make_stale(inner.id)

        assert :ok = perform_job(RefireWorker, refire_args(inner, %{"withdrawal" => false}))

        assert [%{args: %{"withdrawal" => false}}] = refires_of(outer)
      end
    end

    test "an unpublish marks the jobs it enqueues", %{admin: admin} do
      shared = live_page(admin, %{blocks: [picture()]})
      host = embedded(admin, shared)

      CMS.unpublish_page!(shared, %{}, actor: admin)

      assert [%{args: %{"withdrawal" => true}}] = refires_of(host)
    end

    test "a narrowed audience marks the fire it enqueues", %{admin: admin} do
      shared = live_page(admin, %{})
      drain()

      CMS.update_page!(shared, %{audience: :member}, actor: admin)

      assert [%{args: %{"withdrawal" => true}}] =
               Enum.filter(all_enqueued(worker: FireWorker), &(&1.args["id"] == shared.id))
    end

    test "an ordinary edit's fire carries no withdrawal", %{admin: admin} do
      shared = live_page(admin, %{})
      drain()

      CMS.update_page!(shared, %{title: "Renamed"}, actor: admin)

      assert [%{args: args}] =
               Enum.filter(all_enqueued(worker: FireWorker), &(&1.args["id"] == shared.id))

      refute Map.has_key?(args, "withdrawal")
    end
  end

  describe "a job from before the reason existed" do
    # A re-fire queued by the release before this one carries no
    # `"withdrawal"`. It cannot be told from a withdrawal's, so its own bust
    # goes to every node.
    test "still runs, and tells every node", %{admin: admin} do
      host = live_page(admin, %{})
      drain()
      Cachex.put(Cache.cache_name(), payload_key(host), :stale)
      listen()

      args = refire_args(host, %{})
      refute Map.has_key?(args, "withdrawal")

      assert :ok = perform_job(RefireWorker, args)

      assert_dropped_here(host)
      assert_broadcast(host)
    end

    # Not as a withdrawal: a sweep in flight at the deploy would then send a
    # message per document out to the hop cap. The release that queued the
    # job busted on one node at every hop, so nothing is lost by it.
    test "passes the wave on as an ordinary one", %{admin: admin} do
      inner = live_page(admin, %{})
      outer = live_page(admin, %{blocks: [fragment_block(inner)]})
      drain()

      assert :ok = perform_job(RefireWorker, refire_args(inner, %{}))

      assert [%{args: %{"withdrawal" => false}}] = refires_of(outer)
    end
  end

  describe "deduplication" do
    defp refire(extra) do
      %{"org_id" => KilnCMS.Accounts.default_org_id(), "type" => "page", "visited" => []}
      |> Map.merge(extra)
      |> RefireWorker.new()
      |> Oban.insert!()
    end

    defp fire(extra) do
      %{"org_id" => KilnCMS.Accounts.default_org_id(), "type" => "page"}
      |> Map.merge(extra)
      |> FireWorker.new()
      |> Oban.insert!()
    end

    test "a pending ordinary refire does not absorb a withdrawal's" do
      id = Ecto.UUID.generate()

      assert %{conflict?: false} = refire(%{"id" => id, "through" => nil, "withdrawal" => false})
      assert %{conflict?: false} = refire(%{"id" => id, "through" => nil, "withdrawal" => true})
      # The same again is absorbed, as before.
      assert %{conflict?: true} = refire(%{"id" => id, "through" => nil, "withdrawal" => true})
    end

    test "a pending refire from the release before does not absorb a withdrawal's" do
      id = Ecto.UUID.generate()

      assert %{conflict?: false} = refire(%{"id" => id, "through" => nil})
      assert %{conflict?: false} = refire(%{"id" => id, "through" => nil, "withdrawal" => true})
    end

    test "a pending ordinary fire does not absorb a withdrawal's" do
      id = Ecto.UUID.generate()

      assert %{conflict?: false} = fire(%{"id" => id})
      assert %{conflict?: false} = fire(%{"id" => id, "withdrawal" => true})
    end

    test "a pending withdrawal's fire absorbs an ordinary one" do
      id = Ecto.UUID.generate()

      assert %{conflict?: false} = fire(%{"id" => id, "withdrawal" => true})
      assert %{conflict?: true} = fire(%{"id" => id})
    end

    test "an edit queued before a narrowed audience still leaves a withdrawal queued",
         %{admin: admin} do
      shared = live_page(admin, %{blocks: [picture()]})
      host = embedded(admin, shared)

      edited = CMS.update_page!(shared, %{blocks: [picture("replaced")]}, actor: admin)
      CMS.update_page!(edited, %{audience: :member}, actor: admin)

      fires = Enum.filter(all_enqueued(worker: FireWorker), &(&1.args["id"] == shared.id))
      assert Enum.any?(fires, &(&1.args["withdrawal"] == true))

      listen()
      drain()

      assert_broadcast(host)
    end
  end

  # Not part of the fix: what hid the defect for a fragment with words in it.
  # Kept so a change to that side effect shows up here.
  test "a fragment with words already reached every node, through the host's search text",
       %{admin: admin} do
    shared = live_page(admin, %{blocks: [%{"_type" => "heading", "text" => "Retract"}]})
    host = embedded(admin, shared)
    listen()

    assert :ok = perform_job(RefireWorker, refire_args(host, %{"withdrawal" => false}))
    refute_broadcast(host)

    CMS.unpublish_page!(shared, %{}, actor: admin)
    drain()

    assert_broadcast(host)
  end
end
