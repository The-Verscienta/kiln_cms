defmodule KilnCMS.Cache.ContentFillGuardTest do
  @moduledoc """
  `KilnCMS.Cache` fills go through `KilnCMS.Cache.FillGuard` (#3431).

  Each test holds a fill inside its fallback (it has read, it has not stored),
  runs one shape of bust, then lets the fill finish. The fill's caller is
  still served what it read, and nothing is stored: the next read computes
  again. A fill that begins after the bust is stored as before.

  Asserted on what the cache holds for a key of the test's own org, never on
  the global `[:kiln_cms, :cache, :fill_discarded]` counts.
  """
  # async: false — the shared, app-wide content cache, its full clears, and
  # the named `ClusterBust` subscriber.
  use ExUnit.Case, async: false

  import Cachex.Spec, only: [cache: 1, hook: 1, hooks: 1]

  alias KilnCMS.Cache
  alias KilnCMS.Cache.ClusterBust

  @ttl :timer.minutes(5)

  setup do
    Cache.bust_published()
    %{org: Ash.UUID.generate(), slug: "fill-#{System.unique_integer([:positive])}"}
  end

  # Start `fetch` in a task with a fallback that reports it has read, then
  # waits; `finish/1` lets it return `:old` and answers what the task got.
  defp hold(fetch) do
    test = self()

    task =
      Task.async(fn ->
        fetch.(fn ->
          send(test, {:reading, self()})

          receive do
            :go -> :old
          end
        end)
      end)

    assert_receive {:reading, reader}, 2_000
    {task, reader}
  end

  defp finish({task, reader}) do
    send(reader, :go)
    Task.await(task, 5_000)
  end

  defp to_subscriber(message) do
    send(ClusterBust, message)
    _ = :sys.get_state(ClusterBust)
    :ok
  end

  # A fill straddling the bust: served `:old`, stored nothing. Then a fill
  # begun after the bust is stored.
  defp assert_straddle_discarded(fetch, bust) do
    held = hold(fetch)
    bust.()

    assert finish(held) == :old
    assert fetch.(fn -> :new end) == :new, "the straddling fill stored its value"
    assert fetch.(fn -> :newer end) == :new, "a fill begun after the bust was not stored"
  end

  describe "a fill straddling a single-key bust stores nothing" do
    test "Cache.fetch/3 and a local bust", %{org: org} do
      key = Cache.llms_key(org)

      assert_straddle_discarded(&Cache.fetch(key, @ttl, &1), fn -> Cache.bust_llms(org) end)
    end

    test "Cache.bust/3, for both published shapes", %{org: org, slug: slug} do
      for fetch <- [
            &Cache.fetch_published(org, "page", slug, "en", &1),
            &Cache.fetch_published_payload(org, "page", slug, "en", &1)
          ] do
        assert_straddle_discarded(fetch, fn -> Cache.bust(org, "page", slug) end)
      end
    end

    test "ClusterBust.broadcast/1's local delete, on the sending node", %{org: org} do
      key = Cache.branding_key(org)

      assert_straddle_discarded(&Cache.fetch(key, @ttl, &1), fn -> Cache.bust_branding(org) end)
    end

    test "ClusterBust's {:bust_keys, _}, on a receiving node", %{org: org} do
      key = Cache.branding_key(org)

      assert_straddle_discarded(&Cache.fetch(key, @ttl, &1), fn ->
        to_subscriber({:bust_keys, [key]})
      end)
    end
  end

  describe "a fill straddling a prefix bust stores nothing" do
    test "bust_payloads/1, on the sending node", %{org: org, slug: slug} do
      assert_straddle_discarded(
        &Cache.fetch_published_payload(org, "page", slug, "en", &1),
        fn -> Cache.bust_payloads(org) end
      )
    end

    test "bust_payloads(nil), every site's payloads", %{org: org, slug: slug} do
      assert_straddle_discarded(
        &Cache.fetch_published_payload(org, "page", slug, "en", &1),
        fn -> Cache.bust_payloads(nil) end
      )
    end

    test "bust_all_feeds/1", %{org: org} do
      key = Cache.feed_key(org, "post/category/news", :atom)

      assert_straddle_discarded(&Cache.fetch(key, @ttl, &1), fn -> Cache.bust_all_feeds(org) end)
    end

    test "ClusterBust's {:bust_prefix, _}, on a receiving node", %{org: org} do
      key = Cache.feed_key(org, nil, :json)

      assert_straddle_discarded(&Cache.fetch(key, @ttl, &1), fn ->
        to_subscriber({:bust_prefix, "feed:#{org}:"})
      end)
    end

    test "a prefix bust of another site leaves the fill alone", %{org: org, slug: slug} do
      fetch = &Cache.fetch_published_payload(org, "page", slug, "en", &1)
      held = hold(fetch)
      Cache.bust_payloads(Ash.UUID.generate())

      assert finish(held) == :old
      assert fetch.(fn -> :new end) == :old
    end

    test "a prefix bust of the other shape leaves the fill alone", %{org: org, slug: slug} do
      fetch = &Cache.fetch_published(org, "page", slug, "en", &1)
      held = hold(fetch)
      Cache.bust_payloads(org)

      assert finish(held) == :old
      assert fetch.(fn -> :new end) == :old
    end
  end

  describe "a fill straddling a full clear stores nothing" do
    test "bust_published/0", %{org: org, slug: slug} do
      assert_straddle_discarded(
        &Cache.fetch_published(org, "page", slug, "en", &1),
        &Cache.bust_published/0
      )
    end

    test "flush_delivery/0, which still counts what it cleared", %{org: org, slug: slug} do
      :seeded = Cache.fetch(Cache.llms_key(org), @ttl, fn -> :seeded end)
      fetch = &Cache.fetch_published(org, "page", slug, "en", &1)
      held = hold(fetch)

      assert %{published: published} = Cache.flush_delivery()
      assert published >= 1

      assert finish(held) == :old
      assert fetch.(fn -> :new end) == :new
      assert fetch.(fn -> :newer end) == :new
    end

    test "ClusterBust's {:bust_all, _} from another node", %{org: org, slug: slug} do
      assert_straddle_discarded(
        &Cache.fetch_published(org, "page", slug, "en", &1),
        fn -> to_subscriber({:bust_all, :other@node}) end
      )
    end
  end

  test "a fill with no bust in its way is stored", %{org: org, slug: slug} do
    fetch = &Cache.fetch_published(org, "page", slug, "en", &1)
    held = hold(fetch)
    Cache.bust(org, "page", "another-#{slug}")

    assert finish(held) == :old
    assert fetch.(fn -> :new end) == :old
  end

  # A request that misses after the write's bust can still join, as a
  # Courier waiter, a fill that began before the commit. That fill is
  # discarded, and its value is the owner's alone: the waiter computes its
  # own answer rather than being served the one the write replaced.
  describe "a waiter on a fill that is discarded" do
    test "computes its own value; the owner is served what it read", %{org: org, slug: slug} do
      for fetch <- [
            &Cache.fetch_published(org, "page", slug, "en", &1),
            &Cache.fetch(Cache.session_policy_key(org), @ttl, &1)
          ] do
        owner = hold(fetch)
        Cache.bust(org, "page", slug)
        Cache.bust_session_policy(org)

        waiter = Task.async(fn -> fetch.(fn -> :new end) end)
        await_parked_in_cachex(waiter.pid)

        assert finish(owner) == :old
        assert Task.await(waiter, 5_000) == :new
        # Neither was stored: the waiter's own compute is uncached.
        assert fetch.(fn -> :newest end) == :newest
      end
    end

    test "is served the fill's value when the fill was stored", %{org: org, slug: slug} do
      fetch = &Cache.fetch_published(org, "page", slug, "en", &1)
      owner = hold(fetch)
      waiter = Task.async(fn -> fetch.(fn -> :not_run end) end)
      await_parked_in_cachex(waiter.pid)

      assert finish(owner) == :old
      assert Task.await(waiter, 5_000) == :old
    end

    # The Courier hands out a finished fill until it has handled its reply. So
    # a request that missed after the bust can be given the value the bust has
    # just deleted, and, filling a value of its own from it, would store that
    # value as one begun after the bust (#3695).
    test "computes its own value when the fill was stored, then busted", %{org: org} do
      source = Cache.branding_key(org)
      derived = Cache.compliance_key(org)
      fetch = &Cache.fetch(source, @ttl, &1)

      {owner, courier_worker} = hold(fetch)
      stop_after_store(courier_worker, source)
      Cache.bust_branding(org)

      derive =
        Task.async(fn ->
          Cache.fetch(derived, @ttl, fn -> {:from, fetch.(fn -> :new end)} end)
        end)

      await_waiters(source, 2)
      :erlang.resume_process(courier_worker)

      assert Task.await(owner, 5_000) == :old
      assert Task.await(derive, 5_000) == {:from, :new}
      assert Cache.peek(derived) == {:from, :new}
    end
  end

  describe "a fill that uses something its caller read earlier" do
    test "is not stored when a bust landed after the caller's :began", %{org: org} do
      key = Cache.llms_key(org)
      began = Cache.FillGuard.begin()
      Cache.bust_llms(org)

      assert Cache.fetch(key, @ttl, fn -> :old end, began: began) == :old
      assert Cache.peek(key) == nil

      assert Cache.fetch(key, @ttl, fn -> :new end, began: Cache.FillGuard.begin()) == :new
      assert Cache.peek(key) == :new
    end
  end

  # Let the held fill store its value, and stop its process before it can tell
  # the Courier: suspended while the lock queue holds its put.
  defp stop_after_store(worker, key) do
    queue = Process.whereis(:"#{Cache.cache_name()}_locksmith")
    :ok = :sys.suspend(queue)

    try do
      send(worker, :go)
      await(fn -> parked_in_cachex?(worker) end)
      true = :erlang.suspend_process(worker)
    after
      :ok = :sys.resume(queue)
    end

    await(fn -> Cache.peek(key) == :old end)
  end

  # `count` callers are joined to the Courier's task for `key`.
  defp await_waiters(key, count) do
    await(fn ->
      {_cache, tasks} = :sys.get_state(:"#{Cache.cache_name()}_courier")
      match?({_worker, callers} when length(callers) == count, tasks[key])
    end)
  end

  defp await(condition, tries \\ 400) do
    cond do
      condition.() ->
        :ok

      tries == 0 ->
        flunk("the condition never held")

      true ->
        Process.sleep(5)
        await(condition, tries - 1)
    end
  end

  # The waiter is blocked on the Courier's reply, so it joined the held fill
  # rather than arriving after it.
  defp await_parked_in_cachex(pid), do: await(fn -> parked_in_cachex?(pid) end)

  defp parked_in_cachex?(pid) do
    with {:current_function, {:gen, :do_call, 4}} <- Process.info(pid, :current_function),
         {:current_stacktrace, stack} <- Process.info(pid, :current_stacktrace) do
      Enum.any?(stack, fn {module, _f, _a, _loc} ->
        module |> inspect() |> String.starts_with?("Cachex.")
      end)
    else
      _ -> false
    end
  end

  test "a nil (not found) is still not stored", %{org: org, slug: slug} do
    assert Cache.fetch_published(org, "page", slug, "en", fn -> nil end) == nil
    assert Cache.fetch_published(org, "page", slug, "en", fn -> :now_here end) == :now_here
  end

  describe "a prefix that does not end in a colon" do
    test "is refused by drop_prefix/1" do
      assert_raise ArgumentError, fn -> Cache.drop_prefix("feed") end
    end

    test "is dropped by the subscriber, which keeps running", %{org: org} do
      key = Cache.branding_key(org)
      :v = Cache.fetch(key, @ttl, fn -> :v end)
      pid = Process.whereis(ClusterBust)

      to_subscriber({:bust_prefix, "branding"})

      assert Process.whereis(ClusterBust) == pid
      assert Cache.peek(key) == :v
    end
  end

  # The cap is enforced by `Cachex.Limit.Evented` on each put notification.
  # The fills now store through `FillGuard.put/5`, which uses `Cachex.put/4`,
  # so the hook still sees every one (before, it saw the `:fetch`).
  test "fills past the content cache's size cap are still evicted" do
    for n <- 1..10_100, do: Cache.fetch("cap-test:#{n}", @ttl, fn -> n end)

    {:ok, cache(hooks: hooks(post: post))} = Cachex.inspect(Cache.cache_name(), :cache)
    [hook(name: limiter)] = Enum.filter(post, &match?(hook(module: Cachex.Limit.Evented), &1))
    _ = :sys.get_state(limiter)

    assert {:ok, size} = Cachex.size(Cache.cache_name())
    # Pruned back by a tenth of the cap once it was passed, not emptied.
    assert size in 9_000..10_000
  end
end
