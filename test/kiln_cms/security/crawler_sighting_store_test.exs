defmodule KilnCMS.Security.CrawlerSightingStoreTest do
  @moduledoc """
  The shared first sightings behind `CrawlerVerification.listing_overdue?/3`
  (#2852): one upsert that keeps the earliest live sighting, an expiry each
  question moves on, a per-network cap (#3504), a prune, and a table no
  person reads.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Keys.ClientDigest
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Security.CrawlerSightingStore, as: Store

  @ttl :timer.hours(48)

  defp key, do: "inet:198.51.100.#{System.unique_integer([:positive])}"
  defp wall, do: System.system_time(:millisecond)

  # Distinct clients in one IPv4 /16 (first two octets fixed), and that /16.
  defp v4_client(a, b, i), do: "inet:#{a}.#{b}.#{div(i, 256)}.#{rem(i, 256)}"
  defp v4_network(a, b), do: "inet:#{a}.#{b}.0.0/16"

  # Clients that differ in their /64 but share a /48, and that /48.
  defp v6_client(a, b, c, d), do: "inet6:#{:inet.ntoa({a, b, c, d, 0, 0, 0, 0})}/64"
  defp v6_network(a, b, c), do: "inet6:#{:inet.ntoa({a, b, c, 0, 0, 0, 0, 0})}/48"

  describe "record/4" do
    test "the first record dates the sighting by the database clock" do
      k = key()

      assert {:ok, first_seen} = Store.record(k, nil, :duckduckgo, @ttl)
      assert_in_delta first_seen, wall(), :timer.minutes(1)
      assert {^first_seen, ttl} = Store.fetch(k, :duckduckgo)
      assert_in_delta ttl, @ttl, :timer.minutes(1)
    end

    test "a later record keeps the first sighting and moves the expiry on" do
      k = key()
      Store.put(k, nil, :duckduckgo, wall() - :timer.hours(30), 60_000)

      assert {:ok, first_seen} = Store.record(k, nil, :duckduckgo, @ttl)
      assert first_seen <= wall() - :timer.hours(30)
      assert {^first_seen, ttl} = Store.fetch(k, :duckduckgo)
      assert ttl > :timer.hours(47)
    end

    test "a lapsed sighting starts again" do
      k = key()
      old = wall() - :timer.hours(30)
      Store.put(k, nil, :duckduckgo, old, -1_000)

      assert {:ok, first_seen} = Store.record(k, nil, :duckduckgo, @ttl)
      assert first_seen > old
    end

    test "each engine has a sighting of its own" do
      k = key()
      Store.put(k, nil, :duckduckgo, wall() - :timer.hours(30), @ttl)

      assert {:ok, first_seen} = Store.record(k, nil, :google, @ttl)
      assert_in_delta first_seen, wall(), :timer.minutes(1)
    end

    # A plain SHA-256 of an IPv4 key is reversed by hashing every address
    # (#3501); the row holds the HMAC, and every seam finds it.
    test "the row holds the client's HMAC, not its SHA-256" do
      k = key()
      assert {:ok, _} = Store.record(k, nil, :duckduckgo, @ttl)

      %{rows: rows} =
        Repo.query!("SELECT key_hash FROM crawler_sightings WHERE engine = 'duckduckgo'")

      hashes = List.flatten(rows)
      assert ClientDigest.digest(k) in hashes
      assert Store.key_hash(k) == ClientDigest.digest(k)
      refute :crypto.hash(:sha256, k) in hashes

      assert {_first_seen, _ttl} = Store.fetch(k, :duckduckgo)
      assert :ok = Store.forget(k)

      refute ClientDigest.digest(k) in List.flatten(
               Repo.query!("SELECT key_hash FROM crawler_sightings").rows
             )
    end

    # The network, like the client, reaches the table only as its HMAC
    # (#3504): a `pg_dump` names no /16 or /48 in the clear.
    test "the network is stored as its HMAC, never in the clear" do
      k = key()
      net = v4_network(198, 51)
      assert {:ok, _} = Store.record(k, net, :duckduckgo, @ttl)

      %{rows: [[network_hash]]} =
        Repo.query!("SELECT network_hash FROM crawler_sightings WHERE key_hash = $1", [
          Store.key_hash(k)
        ])

      assert network_hash == ClientDigest.digest(net)
      refute network_hash == net
    end

    test "inside a transaction nothing is written" do
      k = key()

      assert {:ok, {:unavailable, :in_transaction}} =
               Repo.transaction(fn -> Store.record(k, nil, :duckduckgo, @ttl) end)

      assert Store.fetch(k, :duckduckgo) == nil
    end
  end

  # Owner decision (b), #3504: one network (an IPv4 /16, an IPv6 /48) can
  # hold at most `cap` live rows per engine; a client past the cap inherits
  # the network's earliest live sighting, so it is counted on the network's
  # clock, never granted a fresh grace clock of its own.
  describe "record/5 — the per-network cap" do
    # Test D.
    test "a /16 may create 256 live sightings; those past it inherit the earliest" do
      a = 198
      b = 51
      net = v4_network(a, b)

      firsts =
        for i <- 0..255 do
          assert {:ok, first_seen} = Store.record(v4_client(a, b, i), net, :duckduckgo, @ttl)
          assert_in_delta first_seen, wall(), :timer.minutes(1)
          first_seen
        end

      earliest = Enum.min(firsts)

      # The 257th and 258th distinct clients are past the cap: each inherits
      # the network's earliest live sighting, not a fresh `now` (a fresh now
      # would differ between the two and from `earliest`).
      assert {:ok, over_257} = Store.record(v4_client(a, b, 256), net, :duckduckgo, @ttl)
      assert {:ok, over_258} = Store.record(v4_client(a, b, 257), net, :duckduckgo, @ttl)
      assert over_257 == earliest
      assert over_258 == earliest
    end

    # Test E.
    test "a client past the cap inherits the network's earliest LIVE sighting, not now" do
      a = 203
      b = 0
      net = v4_network(a, b)
      old = wall() - :timer.hours(30)

      # Age the network's earliest row into the past, kept live.
      Store.put(v4_client(a, b, 0), net, :duckduckgo, old, @ttl)
      assert {:ok, _} = Store.record(v4_client(a, b, 1), net, :duckduckgo, @ttl, 3)
      assert {:ok, _} = Store.record(v4_client(a, b, 2), net, :duckduckgo, @ttl, 3)

      # The network holds 3 live rows (old, now, now). The 4th is past the cap.
      assert {:ok, over} = Store.record(v4_client(a, b, 3), net, :duckduckgo, @ttl, 3)
      assert over == old
      assert over < wall() - :timer.hours(29)
    end

    test "a lapsed existing client re-entering a capped network gets no fresh grace" do
      a = 198
      b = 51
      net = v4_network(a, b)
      old = wall() - :timer.hours(30)

      # Fill the network to its cap (3) with live rows: an aged earliest + two fresh.
      Store.put(v4_client(a, b, 0), net, :duckduckgo, old, @ttl)
      assert {:ok, _} = Store.record(v4_client(a, b, 1), net, :duckduckgo, @ttl, 3)
      assert {:ok, _} = Store.record(v4_client(a, b, 2), net, :duckduckgo, @ttl, 3)

      # An existing client in the network whose own sighting has lapsed (not yet pruned).
      reentrant = v4_client(a, b, 9)
      Store.put(reentrant, net, :duckduckgo, wall() - :timer.hours(10), -1_000)

      # It re-records against the still-capped network (3 live) via ON CONFLICT.
      assert {:ok, back} = Store.record(reentrant, net, :duckduckgo, @ttl, 3)

      # It is never handed a fresh grace clock: it keeps its own (old) first_seen
      # or inherits the network's earliest — never ~now — so a re-entering address
      # cannot multiply a network's grace past the cap.
      assert back < wall() - :timer.hours(1)
    end

    test "distinct networks and distinct engines are independent (no cross-bleed)" do
      net = v4_network(203, 0)
      old = wall() - :timer.hours(30)

      Store.put(v4_client(203, 0, 0), net, :duckduckgo, old, @ttl)
      assert {:ok, _} = Store.record(v4_client(203, 0, 1), net, :duckduckgo, @ttl, 3)
      assert {:ok, _} = Store.record(v4_client(203, 0, 2), net, :duckduckgo, @ttl, 3)
      # The network is now at its cap for duckduckgo.
      assert {:ok, capped} = Store.record(v4_client(203, 0, 3), net, :duckduckgo, @ttl, 3)
      assert capped == old

      # A different /16 at the same engine is not capped by this one.
      other_net = v4_network(203, 1)
      assert {:ok, other} = Store.record(v4_client(203, 1, 9), other_net, :duckduckgo, @ttl, 3)
      assert_in_delta other, wall(), :timer.minutes(1)

      # A different engine in the same filled network is not capped either.
      assert {:ok, engine} = Store.record(v4_client(203, 0, 4), net, :google, @ttl, 3)
      assert_in_delta engine, wall(), :timer.minutes(1)
    end

    # Test F.
    test "a /48 bounds its /64s the same way (IPv6)" do
      a = 0x2001
      b = 0xDB8
      c = 1
      net = v6_network(a, b, c)
      old = wall() - :timer.hours(30)

      # Clients differ in the /64 (the 4th hextet) but share the /48.
      Store.put(v6_client(a, b, c, 0), net, :duckduckgo, old, @ttl)
      assert {:ok, _} = Store.record(v6_client(a, b, c, 1), net, :duckduckgo, @ttl, 3)
      assert {:ok, _} = Store.record(v6_client(a, b, c, 2), net, :duckduckgo, @ttl, 3)

      assert {:ok, over} = Store.record(v6_client(a, b, c, 3), net, :duckduckgo, @ttl, 3)
      assert over == old
    end

    # Test G (fail-safe): an unavailable store answers `{:unavailable, _}`
    # and never a raise, so the caller keeps the claim exempt; the cap never
    # promotes a client to an immediately-counted fresh sighting on its own.
    test "a process the database will not serve gets :unavailable, never a raise" do
      parent = self()
      ref = make_ref()

      spawn(fn ->
        send(parent, {ref, Store.record(key(), v4_network(198, 51), :duckduckgo, @ttl)})
      end)

      assert_receive {^ref, {:unavailable, %DBConnection.OwnershipError{}}}, 5_000
    end
  end

  describe "prune" do
    test "deletes lapsed sightings and keeps live ones" do
      lapsed = key()
      live = key()
      Store.put(lapsed, nil, :duckduckgo, wall(), -1_000)
      Store.put(live, nil, :duckduckgo, wall(), @ttl)

      assert Store.prune() >= 1
      assert Store.fetch(lapsed, :duckduckgo) == nil
      assert {_first_seen, _ttl} = Store.fetch(live, :duckduckgo)
    end

    test "the scheduled prune is the system actor's, and nobody reads a sighting" do
      lapsed = key()
      Store.put(lapsed, nil, :duckduckgo, wall(), -1_000)

      assert Security.prune_crawler_sightings!(actor: KilnCMS.SystemActor.new(:operator)) >= 1
      assert Store.fetch(lapsed, :duckduckgo) == nil

      admin = %KilnCMS.Accounts.User{id: Ecto.UUID.generate(), role: :admin}

      assert {:error, %Ash.Error.Forbidden{}} = Security.prune_crawler_sightings(actor: admin)
      assert {:error, %Ash.Error.Forbidden{}} = Security.prune_crawler_sightings()

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.prune_crawler_sightings(actor: KilnCMS.SystemActor.new(:security))

      # A read policy that forbids filters rather than raising: nobody sees
      # a row, not even the one just written.
      Store.put(key(), nil, :duckduckgo, wall(), @ttl)
      assert {:ok, []} = Security.list_crawler_sightings(actor: admin)

      assert {:ok, []} =
               Security.list_crawler_sightings(actor: KilnCMS.SystemActor.new(:operator))
    end
  end
end
