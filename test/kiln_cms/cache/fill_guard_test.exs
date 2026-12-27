defmodule KilnCMS.Cache.FillGuardTest do
  @moduledoc """
  `KilnCMS.Cache.FillGuard` (#2972): a fill that began before a bust (or a
  clear) is served but never stored, a fill that began after it is stored, and
  every call is total when the cache's lock queue cannot be reached.

  Each test runs against a Cachex instance of its own, and the marks it leaves
  in the generation store are keyed by that instance's name, so nothing here
  touches state another test reads.
  """
  use ExUnit.Case, async: true

  import Cachex.Spec, only: [hook: 1]
  import ExUnit.CaptureLog

  alias KilnCMS.Cache.FillGuard

  setup do
    cache = :"fill_guard_test_#{System.unique_integer([:positive])}"
    start_supervised!({Cachex, name: cache, transactions: true})
    %{cache: cache}
  end

  # The bust's own mark, read back, so a test can begin a fill at exactly the
  # bust's time.
  defp mark_of(cache, key) do
    {:ok, at} = Cachex.get(KilnCMS.Cache.generation_cache_name(), {:fill_mark, cache, key})
    at
  end

  defp listen_for_discards(cache),
    do: listen(cache, [:kiln_cms, :cache, :fill_discarded], :discarded)

  defp listen_for_unmarked(cache),
    do: listen(cache, [:kiln_cms, :cache, :bust_unmarked], :unmarked)

  # Other async tests emit the same events for their own caches. The filter
  # is in the body, not the head: a handler that raises on their events is
  # detached by `:telemetry`, and this test would miss its own.
  defp listen(cache, event, tag) do
    handler = "fill-guard-test-#{System.unique_integer([:positive])}"
    test = self()

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _event, measurements, metadata, _config ->
          if metadata[:cache] == cache, do: send(test, {tag, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  describe "put/5" do
    test "stores a fill no bust has touched, with the given options", %{cache: cache} do
      began = FillGuard.begin()

      assert :stored = FillGuard.put(cache, "k", :v, [expire: :timer.minutes(1)], began)
      assert {:ok, :v} = Cachex.get(cache, "k")
      assert {:ok, ttl} = Cachex.ttl(cache, "k")
      assert is_integer(ttl) and ttl > 0 and ttl <= :timer.minutes(1)
    end

    test "discards a fill that began before a bust of its key", %{cache: cache} do
      listen_for_discards(cache)
      began = FillGuard.begin()
      :ok = FillGuard.bust(cache, ["k"])

      assert :discarded = FillGuard.put(cache, "k", :old, [], began)
      assert {:ok, nil} = Cachex.get(cache, "k")
      assert_received {:discarded, %{count: 1}, %{reason: :busted}}
    end

    test "discards a fill that began at the very time of the bust", %{cache: cache} do
      :ok = FillGuard.bust(cache, ["k"])
      at = mark_of(cache, "k")

      assert :discarded = FillGuard.put(cache, "k", :old, [], at)
      assert :stored = FillGuard.put(cache, "k", :new, [], at + 1)
      assert {:ok, :new} = Cachex.get(cache, "k")
    end

    test "stores a fill that began after the bust", %{cache: cache} do
      :ok = FillGuard.bust(cache, ["k"])
      began = FillGuard.begin()

      assert :stored = FillGuard.put(cache, "k", :new, [], began)
      assert {:ok, :new} = Cachex.get(cache, "k")
    end

    test "a bust of another key leaves the fill alone", %{cache: cache} do
      began = FillGuard.begin()
      :ok = FillGuard.bust(cache, ["other"])

      assert :stored = FillGuard.put(cache, "k", :v, [], began)
    end

    test "a bust of the same key in another cache leaves the fill alone", %{cache: cache} do
      other = :"#{cache}_other"

      start_supervised!(
        Supervisor.child_spec({Cachex, name: other, transactions: true}, id: other)
      )

      began = FillGuard.begin()
      :ok = FillGuard.bust(other, ["k"])

      assert :stored = FillGuard.put(cache, "k", :v, [], began)
    end

    test "discards a fill that began before a clear", %{cache: cache} do
      listen_for_discards(cache)
      began = FillGuard.begin()
      0 = FillGuard.clear(cache)

      assert :discarded = FillGuard.put(cache, "k", :old, [], began)
      assert {:ok, nil} = Cachex.get(cache, "k")
      assert_received {:discarded, _, %{reason: :busted}}

      assert :stored = FillGuard.put(cache, "k", :new, [], FillGuard.begin())
    end

    test "discards a fill that began longer ago than the window, and says so", %{cache: cache} do
      listen_for_discards(cache)
      window = System.convert_time_unit(FillGuard.window(), :millisecond, :native)
      began = FillGuard.begin() - window - 1

      log =
        capture_log(fn ->
          assert :discarded = FillGuard.put(cache, "secret-key", :old, [], began)
        end)

      assert {:ok, nil} = Cachex.get(cache, "secret-key")
      assert_received {:discarded, _, %{reason: :too_old}}
      assert log =~ "outlived the window"
      refute log =~ "secret-key"
    end

    test "discards a fill that began before a prefix bust of its key", %{cache: cache} do
      began = FillGuard.begin()
      :ok = FillGuard.bust_prefix(cache, "published:payload:org-a:")

      assert :discarded =
               FillGuard.put(cache, "published:payload:org-a:page:en:s", :old, [], began)

      assert :discarded = FillGuard.put(cache, "published:payload:org-a:", :old, [], began)
      assert :stored = FillGuard.put(cache, "published:payload:org-b:page:en:s", :v, [], began)
      assert :stored = FillGuard.put(cache, "published:record:org-a:page:en:s", :v, [], began)
      # Only a prefix cut at a `:` is checked: "published:payload:org" is not one.
      assert :stored = FillGuard.put(cache, "published:payload:org-ab:page", :v, [], began)
      assert :stored = FillGuard.put(cache, {"published:payload:org-a:", 1}, :v, [], began)
    end

    test "stores a fill that began after the prefix bust", %{cache: cache} do
      :ok = FillGuard.bust_prefix(cache, "feed:org:")

      assert :stored = FillGuard.put(cache, "feed:org:all:atom", :new, [], FillGuard.begin())
      assert {:ok, :new} = Cachex.get(cache, "feed:org:all:atom")
    end

    test "goes through Cachex.put/4, so the cache's hooks see it" do
      capped = :"fill_guard_capped_#{System.unique_integer([:positive])}"
      limiter = :"#{capped}_limit"

      start_supervised!(
        Supervisor.child_spec(
          {Cachex,
           name: capped,
           transactions: true,
           hooks: [hook(module: Cachex.Limit.Evented, args: {3, [reclaim: 0.5]}, name: limiter)]},
          id: capped
        )
      )

      for n <- 1..10, do: :stored = FillGuard.put(capped, n, n, [], FillGuard.begin())

      # The limiter prunes on each put notification, in its own process: once
      # it has handled every message sent before this call, the cap holds.
      _ = :sys.get_state(limiter)
      assert {:ok, size} = Cachex.size(capped)
      assert size <= 3
    end

    test "a cache that is not running stores nothing and raises nothing" do
      assert :not_stored =
               FillGuard.put(:fill_guard_no_such_cache, "k", :v, [], FillGuard.begin())
    end
  end

  # #3433: `KilnCMS.Firing.Cache` stores a body and its JSON together.
  describe "put_many/5" do
    test "stores every entry when no bust touched any key", %{cache: cache} do
      assert :stored =
               FillGuard.put_many(
                 cache,
                 [{"a", 1}, {"b", 2}],
                 [expire: 60_000],
                 FillGuard.begin()
               )

      assert {:ok, 1} = Cachex.get(cache, "a")
      assert {:ok, 2} = Cachex.get(cache, "b")
      assert {:ok, ttl} = Cachex.ttl(cache, "b")
      assert is_integer(ttl) and ttl > 0
    end

    test "a bust of any one key discards them all", %{cache: cache} do
      listen_for_discards(cache)
      began = FillGuard.begin()
      :ok = FillGuard.bust(cache, ["b"])

      assert :discarded = FillGuard.put_many(cache, [{"a", 1}, {"b", 2}], [], began)
      assert {:ok, nil} = Cachex.get(cache, "a")
      assert {:ok, nil} = Cachex.get(cache, "b")
      assert_received {:discarded, %{count: 1}, %{reason: :busted}}
    end

    test "a clear discards them", %{cache: cache} do
      began = FillGuard.begin()
      _ = FillGuard.clear(cache)

      assert :discarded = FillGuard.put_many(cache, [{"a", 1}], [], began)
      assert {:ok, nil} = Cachex.get(cache, "a")
    end

    test "a cache that is not running stores nothing and raises nothing" do
      assert :not_stored =
               FillGuard.put_many(:fill_guard_no_such_cache, [{"k", 1}], [], FillGuard.begin())
    end
  end

  # #3433: a fire stores the body it wrote rather than busting.
  describe "put_marked/4" do
    test "stores the entries, with the given options", %{cache: cache} do
      assert :ok = FillGuard.put_marked(cache, [{"a", :new}, {"b", :new}], expire: 60_000)
      assert {:ok, :new} = Cachex.get(cache, "a")
      assert {:ok, :new} = Cachex.get(cache, "b")
      assert {:ok, ttl} = Cachex.ttl(cache, "a")
      assert is_integer(ttl) and ttl > 0
    end

    test "a fill that read before the write cannot store over it", %{cache: cache} do
      began = FillGuard.begin()
      :ok = FillGuard.put_marked(cache, [{"k", :new}], [])

      assert :discarded = FillGuard.put(cache, "k", :old, [], began)
      assert :discarded = FillGuard.put_many(cache, [{"k", :old}], [], began)
      assert {:ok, :new} = Cachex.get(cache, "k")
    end

    test "a fill that began after the write is stored", %{cache: cache} do
      :ok = FillGuard.put_marked(cache, [{"k", :new}], [])

      assert :stored = FillGuard.put(cache, "k", :newer, [], FillGuard.begin())
      assert {:ok, :newer} = Cachex.get(cache, "k")
    end

    @tag :capture_log
    test "still stores without a mark store, and reports that it left no mark",
         %{cache: cache} do
      listen_for_unmarked(cache)

      assert :ok = FillGuard.put_marked(cache, [{"k", :new}], [], :fill_guard_test_no_marks)
      assert {:ok, :new} = Cachex.get(cache, "k")
      assert_received {:unmarked, %{count: 1}, %{reason: :mark_failed}}
    end
  end

  describe "when the cache's lock queue cannot be reached" do
    # The queue is called by its registered name, so without the name every
    # transaction exits the caller, as it would while the queue restarts.
    setup %{cache: cache} do
      queue_name = :"#{cache}_locksmith"
      queue = Process.whereis(queue_name)
      Process.unregister(queue_name)
      on_exit(fn -> if Process.alive?(queue), do: Process.register(queue, queue_name) end)
      :ok
    end

    test "a fill stores nothing and exits nothing", %{cache: cache} do
      assert :not_stored = FillGuard.put(cache, "k", :v, [], FillGuard.begin())
      assert {:ok, nil} = Cachex.get(cache, "k")
    end

    test "a multi-key fill stores nothing and exits nothing", %{cache: cache} do
      assert :not_stored = FillGuard.put_many(cache, [{"k", :v}], [], FillGuard.begin())
      assert {:ok, nil} = Cachex.get(cache, "k")
    end

    @tag :capture_log
    test "a marked put still stores, and reports that it left no mark", %{cache: cache} do
      listen_for_unmarked(cache)

      assert :ok = FillGuard.put_marked(cache, [{"k", :new}], [])
      assert {:ok, :new} = Cachex.get(cache, "k")
      assert_received {:unmarked, %{count: 1}, %{reason: :queue_unavailable}}
    end

    @tag :capture_log
    test "a bust still deletes, and reports that it left no mark", %{cache: cache} do
      listen_for_unmarked(cache)
      {:ok, true} = Cachex.put(cache, "k", :old)

      assert :ok = FillGuard.bust(cache, ["k"])
      assert {:ok, nil} = Cachex.get(cache, "k")
      assert_received {:unmarked, %{count: 1}, %{reason: :queue_unavailable}}
    end

    @tag :capture_log
    test "a prefix bust still deletes, and reports that it left no mark", %{cache: cache} do
      listen_for_unmarked(cache)
      {:ok, true} = Cachex.put(cache, "p:k", :old)

      assert :ok = FillGuard.bust_prefix(cache, "p:")
      assert {:ok, nil} = Cachex.get(cache, "p:k")
      assert_received {:unmarked, %{count: 1}, %{reason: :queue_unavailable}}
    end

    @tag :capture_log
    test "a clear still clears, and reports that it left no mark", %{cache: cache} do
      listen_for_unmarked(cache)
      {:ok, true} = Cachex.put(cache, "k", :old)

      assert 1 = FillGuard.clear(cache)
      assert {:ok, nil} = Cachex.get(cache, "k")
      assert_received {:unmarked, _, %{reason: :queue_unavailable}}
    end
  end

  # A mark store that is not running stands in for the generation store
  # being down or restarting: its puts and gets return `{:error, :no_cache}`.
  describe "when the mark store cannot be reached" do
    @down :fill_guard_test_no_mark_store

    @tag :capture_log
    test "a prefix bust still deletes, and reports that it left no mark", %{cache: cache} do
      listen_for_unmarked(cache)
      {:ok, true} = Cachex.put(cache, "p:k", :old)

      assert :ok = FillGuard.bust_prefix(cache, "p:", @down)
      assert {:ok, nil} = Cachex.get(cache, "p:k")
      assert_received {:unmarked, %{count: 1}, %{reason: :mark_failed}}
    end

    @tag :capture_log
    test "a bust still deletes, and reports that it left no mark", %{cache: cache} do
      listen_for_unmarked(cache)
      {:ok, true} = Cachex.put(cache, "k", :old)

      assert :ok = FillGuard.bust(cache, ["k"], @down)
      assert {:ok, nil} = Cachex.get(cache, "k")
      assert_received {:unmarked, %{count: 1}, %{reason: :mark_failed}}
    end

    @tag :capture_log
    test "a clear still clears, and reports that it left no mark", %{cache: cache} do
      listen_for_unmarked(cache)
      {:ok, true} = Cachex.put(cache, "k", :old)

      assert 1 = FillGuard.clear(cache, @down)
      assert {:ok, nil} = Cachex.get(cache, "k")
      assert_received {:unmarked, _, %{reason: :mark_failed}}
    end

    test "a fill stores nothing: no mark can prove it fresh", %{cache: cache} do
      assert :not_stored = FillGuard.put(cache, "k", :v, [], FillGuard.begin(), @down)
      assert {:ok, nil} = Cachex.get(cache, "k")
    end
  end

  test "a bust that wrote its marks reports nothing", %{cache: cache} do
    listen_for_unmarked(cache)

    assert :ok = FillGuard.bust(cache, ["k"])
    assert :ok = FillGuard.bust_prefix(cache, "k:")
    assert 0 = FillGuard.clear(cache)
    refute_received {:unmarked, _, _}
  end

  # What a concurrent fill finds in the cache just before a bust removes an
  # entry: `{began, value}`, taken while the bust runs.
  defmodule ReadsBeforeDelete do
    @moduledoc false
    use Cachex.Hook

    @impl true
    def actions, do: [:del, :clear]
    @impl true
    def async?, do: false
    @impl true
    def type, do: :pre

    @impl true
    def init({test, cache}), do: {:ok, {test, cache}}

    @impl true
    def handle_notify(_action, _result, {test, cache} = state) do
      began = FillGuard.begin()
      {:ok, source} = Cachex.get(cache, "source")
      send(test, {:read, began, source})
      {:ok, state}
    end
  end

  # One bust names a value and another built from it (a site's type registry
  # and its exported schema). Reads don't wait for the bust, so a fill of the
  # second that begins while it runs can still be handed the first.
  describe "a fill that read a cached entry the same bust was about to delete" do
    setup do
      cache = :"fill_guard_test_reads_#{System.unique_integer([:positive])}"

      start_supervised!(
        Supervisor.child_spec(
          {Cachex,
           name: cache,
           transactions: true,
           hooks: [hook(module: ReadsBeforeDelete, args: {self(), cache})]},
          id: cache
        )
      )

      {:ok, true} = Cachex.put(cache, "source", :old)
      %{cache: cache}
    end

    test "is not stored, for a bust of both keys", %{cache: cache} do
      :ok = FillGuard.bust(cache, ["other", "source", "derived"])

      assert_received {:read, _began, :old}
      assert_received {:read, began, :old}
      assert :discarded = FillGuard.put(cache, "derived", {:from, :old}, [], began)
    end

    test "is not stored, for a clear", %{cache: cache} do
      1 = FillGuard.clear(cache)

      assert_received {:read, began, :old}
      assert :discarded = FillGuard.put(cache, "derived", {:from, :old}, [], began)
    end
  end

  describe "bust/2" do
    test "deletes every key it names, and only those", %{cache: cache} do
      for k <- ~w(a b c), do: {:ok, true} = Cachex.put(cache, k, k)

      assert :ok = FillGuard.bust(cache, ["a", "b"])
      assert {:ok, nil} = Cachex.get(cache, "a")
      assert {:ok, nil} = Cachex.get(cache, "b")
      assert {:ok, "c"} = Cachex.get(cache, "c")
    end

    test "its marks expire, after twice the window", %{cache: cache} do
      :ok = FillGuard.bust(cache, ["k"])

      assert {:ok, ttl} =
               Cachex.ttl(KilnCMS.Cache.generation_cache_name(), {:fill_mark, cache, "k"})

      assert ttl > FillGuard.window() and ttl <= 2 * FillGuard.window()
    end
  end

  describe "bust_prefix/2" do
    test "deletes every string key under the prefix, and only those", %{cache: cache} do
      for k <- ["a:1", "a:2", "ab:1", "b:a:1", {"a:", 1}],
          do: {:ok, true} = Cachex.put(cache, k, k)

      assert :ok = FillGuard.bust_prefix(cache, "a:")
      assert {:ok, nil} = Cachex.get(cache, "a:1")
      assert {:ok, nil} = Cachex.get(cache, "a:2")
      assert {:ok, "ab:1"} = Cachex.get(cache, "ab:1")
      assert {:ok, "b:a:1"} = Cachex.get(cache, "b:a:1")
      assert {:ok, {"a:", 1}} = Cachex.get(cache, {"a:", 1})
    end

    test "refuses a prefix that does not end in a colon", %{cache: cache} do
      for prefix <- ["a", "", "a:b"] do
        assert_raise ArgumentError, fn -> FillGuard.bust_prefix(cache, prefix) end
      end
    end

    test "its mark expires, after twice the window", %{cache: cache} do
      :ok = FillGuard.bust_prefix(cache, "a:")

      assert {:ok, ttl} =
               Cachex.ttl(KilnCMS.Cache.generation_cache_name(), {:fill_mark_prefix, cache, "a:"})

      assert ttl > FillGuard.window() and ttl <= 2 * FillGuard.window()
    end
  end

  describe "clear/1" do
    test "answers how many entries it removed", %{cache: cache} do
      for k <- ~w(a b c), do: {:ok, true} = Cachex.put(cache, k, k)

      assert 3 = FillGuard.clear(cache)
      assert {:ok, 0} = Cachex.size(cache)
    end
  end
end
