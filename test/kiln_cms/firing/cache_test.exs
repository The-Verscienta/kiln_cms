defmodule KilnCMS.Firing.CacheTest do
  @moduledoc false
  # async: false — exercises a named, app-wide Cachex instance.
  use ExUnit.Case, async: false

  alias KilnCMS.Cache.ClusterBust
  alias KilnCMS.Firing.Cache
  alias KilnCMS.Firing.Surfaces

  setup_all do
    # Start the named Cachex instance once if the application isn't already
    # supervising it (isolated unit run vs. full `mix test`).
    unless Process.whereis(Cache.cache_name()) do
      {:ok, _} = Application.ensure_all_started(:cachex)
      {:ok, _pid} = Cachex.start_link(Cache.cache_name(), transactions: true)
    end

    :ok
  end

  setup do
    Cachex.clear(Cache.cache_name())
    %{org: KilnCMS.Accounts.default_org_id()}
  end

  test "put/4 stores a body and serves it back", %{org: org} do
    Cache.put(org, :page, "id-1", :web, %{"html" => "hi"})
    assert {:ok, %{"html" => "hi"}} = Cache.get(org, :page, "id-1", :web)
  end

  test "put/4 sets a TTL on the entry (uses :expire, not the ignored :ttl)", %{org: org} do
    Cache.put(org, :post, "id-2", :json, %{"x" => 1})

    # Cachex.ttl returns the remaining lifetime; {:ok, nil} means no expiry was
    # set — which is exactly the bug (:ttl is silently dropped, :expire isn't).
    assert {:ok, ms} = Cachex.ttl(Cache.cache_name(), {org, :post, "id-2", :json})
    assert is_integer(ms) and ms > 0
  end

  test "evict/2 drops every surface for a document", %{org: org} do
    for surface <- [:web, :json, :json_ld], do: Cache.put(org, :page, "id-3", surface, %{})
    Cache.evict(org, :page, "id-3")

    for surface <- [:web, :json, :json_ld] do
      assert :miss = Cache.get(org, :page, "id-3", surface)
      assert :miss = Cache.get_json(org, :page, "id-3", surface)
    end
  end

  # #3433: the cache is per node, and eviction used to be a local
  # `Cachex.del`, so every other node went on serving the old body for up to
  # the TTL. There is no second node here; as in `KilnCMS.Cache.ClusterBustTest`
  # the two halves are tested apart: the writer broadcasts, and the
  # subscriber (`ClusterBust`, the process a second node runs) evicts on
  # receipt.
  describe "on every node (#3433)" do
    setup %{org: org} do
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, ClusterBust.topic())
      id = Ecto.UUID.generate()
      for surface <- Surfaces.all(), do: Cache.put(org, :page, id, surface, %{"v" => "old"})
      %{id: id}
    end

    defp cached?(org, id) do
      Enum.any?(Surfaces.all(), fn surface ->
        Cache.get(org, :page, id, surface) != :miss or
          Cache.get_json(org, :page, id, surface) != :miss
      end)
    end

    defp receive_bust(id) do
      assert_receive {:bust_cache_keys, cache, keys} = message, 2_000
      assert cache == Cache.cache_name()
      assert Enum.any?(keys, &(id in Tuple.to_list(&1)))
      {message, keys}
    end

    test "evict/3 evicts here at once and tells the other nodes", %{org: org, id: id} do
      Cache.evict(org, :page, id)

      refute cached?(org, id)
      {_message, keys} = receive_bust(id)
      # Every surface, the body and its JSON both.
      assert length(keys) == 2 * length(Surfaces.all())
    end

    # The marks are what keep a read-through fill that straddled the
    # eviction from storing the old body afterwards: both ends write them.
    test "evicts with FillGuard bust marks, on either end", %{org: org, id: id} do
      marks = KilnCMS.Cache.generation_cache_name()
      Cache.evict(org, :page, id)
      {message, keys} = receive_bust(id)

      for key <- keys do
        assert {:ok, at} = Cachex.get(marks, {:fill_mark, Cache.cache_name(), key})
        assert is_integer(at)
      end

      # What another node does with the same message.
      began = Cache.begin()
      send(ClusterBust, message)
      _ = :sys.get_state(ClusterBust)

      for key <- keys do
        assert {:ok, at} = Cachex.get(marks, {:fill_mark, Cache.cache_name(), key})
        assert at >= began
      end
    end

    test "evict_elsewhere/3 keeps this node's entries and tells the other nodes",
         %{org: org, id: id} do
      Cache.evict_elsewhere(org, :page, id)
      {message, _keys} = receive_bust(id)

      # This node's own subscriber was skipped: a fire's fresh body stays.
      _ = :sys.get_state(ClusterBust)
      assert cached?(org, id)

      # What another node does with the same message: it evicts.
      send(ClusterBust, message)
      _ = :sys.get_state(ClusterBust)
      refute cached?(org, id)
    end
  end

  # #3433: a read-through fill reads the artifact table, then stores. A
  # re-fire that commits between the two used to be overwritten by the old
  # body it replaced, until the TTL.
  describe "a fill that read before a re-fire (#3433)" do
    setup do
      %{id: Ecto.UUID.generate()}
    end

    test "is stored when nothing ran in between", %{org: org, id: id} do
      began = Cache.begin()

      assert :stored = Cache.fill(org, :page, id, :json, %{"v" => "read"}, began)
      assert {:ok, %{"v" => "read"}} = Cache.get(org, :page, id, :json)
      assert {:ok, ~s({"v":"read"})} = Cache.get_json(org, :page, id, :json)
    end

    test "is not stored over the fire's own body, on the firing node", %{org: org, id: id} do
      began = Cache.begin()
      # The re-fire commits and stores its body (`Engine.persist/4`).
      :ok = Cache.put(org, :page, id, :json, %{"v" => "new"})

      assert :discarded = Cache.fill(org, :page, id, :json, %{"v" => "old"}, began)
      assert {:ok, %{"v" => "new"}} = Cache.get(org, :page, id, :json)
      assert {:ok, ~s({"v":"new"})} = Cache.get_json(org, :page, id, :json)
    end

    test "is not stored after the fire's eviction, on another node", %{org: org, id: id} do
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, ClusterBust.topic())
      began = Cache.begin()

      # The firing node's `evict_elsewhere/3`, as another node receives it.
      Cache.evict_elsewhere(org, :page, id)
      assert_receive {:bust_cache_keys, _cache, _keys} = message, 2_000
      send(ClusterBust, message)
      _ = :sys.get_state(ClusterBust)

      assert :discarded = Cache.fill(org, :page, id, :json, %{"v" => "old"}, began)
      assert :miss = Cache.get(org, :page, id, :json)
      assert :miss = Cache.get_json(org, :page, id, :json)
    end

    test "is not stored after an unpublish's eviction", %{org: org, id: id} do
      began = Cache.begin()
      Cache.evict(org, :page, id)

      assert :discarded = Cache.fill(org, :page, id, :web, %{"v" => "old"}, began)
      assert :miss = Cache.get(org, :page, id, :web)
    end

    test "of another document is stored", %{org: org, id: id} do
      began = Cache.begin()
      :ok = Cache.put(org, :page, Ecto.UUID.generate(), :json, %{"v" => "new"})
      Cache.evict(org, :page, Ecto.UUID.generate())

      assert :stored = Cache.fill(org, :page, id, :json, %{"v" => "read"}, began)
    end
  end

  describe "get_json/4 (#1713)" do
    test "is the encoding of the body beside it", %{org: org} do
      body = %{"title" => "Café \"quoted\"", "blocks" => [%{"n" => 1}], "at" => nil}
      Cache.put(org, :post, "id-4", :json, body)

      assert {:ok, json} = Cache.get_json(org, :post, "id-4", :json)
      assert json == Jason.encode!(body)
    end

    test "follows the body when a re-fire replaces it", %{org: org} do
      Cache.put(org, :post, "id-5", :json, %{"title" => "Old"})
      Cache.put(org, :post, "id-5", :json, %{"title" => "New"})

      assert {:ok, ~s({"title":"New"})} = Cache.get_json(org, :post, "id-5", :json)
    end

    test "misses, rather than serving an older encoding, for a body JSON cannot hold",
         %{org: org} do
      Cache.put(org, :post, "id-6", :json, %{"title" => "Old"})
      Cache.put(org, :post, "id-6", :json, %{"pair" => {1, 2}})

      assert :miss = Cache.get_json(org, :post, "id-6", :json)
      assert {:ok, %{"pair" => {1, 2}}} = Cache.get(org, :post, "id-6", :json)
    end

    test "is per site", %{org: org} do
      Cache.put(org, :post, "id-7", :json, %{"title" => "Mine"})
      assert :miss = Cache.get_json(Ecto.UUID.generate(), :post, "id-7", :json)
    end
  end
end
