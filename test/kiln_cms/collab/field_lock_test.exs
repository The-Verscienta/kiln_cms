defmodule KilnCMS.Collab.FieldLockTest do
  @moduledoc false
  # Each test owns a topic of its own, so the per-record processes never
  # meet; the timings are per process, so a short grace here is nobody
  # else's short grace.
  use ExUnit.Case, async: true

  alias KilnCMS.Collab.FieldLock

  @alice %{id: "alice", name: "Alice"}
  @bob %{id: "bob", name: "Bob"}

  setup do
    topic = "editing:page:#{System.unique_integer([:positive])}"
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, topic)
    {:ok, topic: topic}
  end

  # A lock process with short clocks, registered where the API looks for it.
  defp start(topic, opts) do
    start_supervised!({FieldLock, Keyword.merge([topic: topic], opts)})
  end

  defp unregistered?(topic, tries \\ 50) do
    case Registry.lookup(FieldLock.registry(), topic) do
      [] -> true
      _ when tries > 0 -> Process.sleep(10) && unregistered?(topic, tries - 1)
      _ -> false
    end
  end

  # The lock process of a topic and its private state. Timeouts are driven by
  # sending the timer's own message, read from here, rather than by racing a
  # real clock.
  defp lock_pid(topic) do
    [{pid, _}] = Registry.lookup(FieldLock.registry(), topic)
    pid
  end

  defp lock_state(topic), do: topic |> lock_pid() |> :sys.get_state()

  # Polls until the private holder of `field` satisfies `ready?`, and returns it.
  defp await_holder(topic, field, ready?, tries \\ 100) do
    holder = lock_state(topic).locks[field]

    cond do
      holder && ready?.(holder) -> holder
      tries > 0 -> Process.sleep(5) && await_holder(topic, field, ready?, tries - 1)
      true -> flunk("the holder of #{field} never got ready: #{inspect(holder)}")
    end
  end

  # Waits for a stand-in session to have exited.
  defp await_exit(pid, tries \\ 100) do
    cond do
      not Process.alive?(pid) -> :ok
      tries > 0 -> Process.sleep(5) && await_exit(pid, tries - 1)
      true -> flunk("#{inspect(pid)} never exited")
    end
  end

  # A stand-in session that reports every message it gets to the test,
  # tagged, so a test can assert what a third party was (never) told.
  defp recorder(tag) do
    test = self()

    spawn_link(fn ->
      Stream.repeatedly(fn ->
        receive do
          msg -> send(test, {tag, msg})
        end
      end)
      |> Stream.run()
    end)
  end

  @carol %{id: "carol", name: "Carol"}

  # A stand-in session: a process that lives until told otherwise.
  defp session do
    spawn_link(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end

  describe "acquire/4" do
    test "a free field is granted; the next asker is told who holds it", %{topic: topic} do
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())

      assert_receive {:field_locks, ^topic, %{"title" => %{user_id: "alice", name: "Alice"}}}

      other = session()

      assert {:held, %{user_id: "alice", pid: me}} =
               FieldLock.acquire(topic, "title", @bob, other)

      assert me == self()

      # And the same holds for the holder's own second tab.
      assert {:held, %{user_id: "alice"}} = FieldLock.acquire(topic, "title", @alice, other)
    end

    test "re-focusing a field you hold is a no-op that counts as activity", %{topic: topic} do
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      %{last_keystroke_at: before} = FieldLock.holder(topic, "title")
      Process.sleep(5)

      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      %{last_keystroke_at: after_refocus} = FieldLock.holder(topic, "title")
      assert DateTime.compare(after_refocus, before) == :gt
    end

    test "fields lock independently", %{topic: topic} do
      other = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      assert :ok = FieldLock.acquire(topic, "slug", @bob, other)

      assert %{"title" => %{user_id: "alice"}, "slug" => %{user_id: "bob"}} =
               FieldLock.locks(topic)
    end
  end

  describe "release" do
    test "release/3 frees the field for the holder only", %{topic: topic} do
      other = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())

      # Somebody else's blur cannot let go of a field they don't hold.
      assert :ok = FieldLock.release(topic, "title", other)
      assert %{"title" => _} = FieldLock.locks(topic)

      assert :ok = FieldLock.release(topic, "title", self())
      assert_receive {:field_locks, ^topic, locks} when map_size(locks) == 0
      assert FieldLock.locks(topic) == %{}
    end

    test "release_all/2 frees every field a session holds", %{topic: topic} do
      other = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      assert :ok = FieldLock.acquire(topic, "excerpt", @alice, self())
      assert :ok = FieldLock.acquire(topic, "slug", @bob, other)

      assert :ok = FieldLock.release_all(topic, self())
      assert %{"slug" => %{user_id: "bob"}} = locks = FieldLock.locks(topic)
      assert map_size(locks) == 1
    end

    test "acquire retries when the registered process exits during the call", %{topic: topic} do
      caller = self()

      # Hold the name until the call arrives, then exit normally without
      # answering. This forces the shutdown race without a timing window.
      retiring =
        Task.async(fn ->
          {:ok, _} = Registry.register(FieldLock.registry(), topic, nil)
          send(caller, {:registered, topic})

          receive do
            {:"$gen_call", _from, {:acquire, "title", @alice, ^caller}} ->
              Registry.unregister(FieldLock.registry(), topic)
          end
        end)

      assert_receive {:registered, ^topic}, 2_000
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      assert :ok = Task.await(retiring)
      assert %{"title" => %{user_id: "alice"}} = FieldLock.locks(topic)
      assert :ok = FieldLock.release(topic, "title", self())
    end

    test "the process stops once every field is free and nobody waits", %{topic: topic} do
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      [{pid, _}] = Registry.lookup(FieldLock.registry(), topic)
      ref = Process.monitor(pid)

      assert :ok = FieldLock.release(topic, "title", self())
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      # The Registry drops the name a beat after the process exits.
      assert unregistered?(topic)

      # A record without a process is free without starting one.
      assert FieldLock.locks(topic) == %{}
      assert :ok = FieldLock.release(topic, "title", self())
      assert unregistered?(topic)
    end
  end

  describe "process death and the grace period" do
    test "a dead holder keeps the field through the grace, then loses it", %{topic: topic} do
      start(topic, grace_ms: 60_000)
      holder = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      assert_receive {:field_locks, ^topic, %{"title" => _}}

      send(holder, :stop)
      %{gen: gen} = await_holder(topic, "title", &(&1.grace_timer != nil))

      # Still held while the grace runs: a reload must not cost the lock.
      assert %{"title" => %{user_id: "alice"}} = FieldLock.locks(topic)

      send(lock_pid(topic), {:grace_over, "title", gen})
      assert_receive {:field_locks, ^topic, locks} when map_size(locks) == 0
    end

    test "the grace runs on a real clock", %{topic: topic} do
      start(topic, grace_ms: 50)
      holder = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      send(holder, :stop)

      assert_receive {:field_locks, ^topic, locks} when map_size(locks) == 0, 2_000
    end

    test "the same user coming back inside the grace gets the field straight back",
         %{topic: topic} do
      start(topic, grace_ms: 5_000)
      holder = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      send(holder, :stop)
      # The reload arrives after the old tab is gone.
      await_exit(holder)

      # Somebody else is still refused: the grace is the holder's.
      assert {:held, %{user_id: "alice"}} = FieldLock.acquire(topic, "title", @bob, session())

      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      assert %{"title" => %{pid: me}} = FieldLock.locks(topic)
      assert me == self()
    end
  end

  # A page's process outlives its line until the server notices (#3978).
  describe "a page coming back on a new process" do
    defp page(nonce, opened_at, earlier \\ []),
      do: %{nonce: nonce, earlier: earlier, opened_at: opened_at}

    defp on(user, page), do: Map.put(user, :page, page)

    defp holds(topic, field, user, tag \\ :old) do
      pid = recorder(tag)
      assert :ok = FieldLock.acquire(topic, field, user, pid)
      pid
    end

    test "takes the field from its earlier process, which is told nothing", %{topic: topic} do
      old = holds(topic, "title", on(@alice, page("a", 1)))

      assert :ok = FieldLock.acquire(topic, "title", on(@alice, page("b", 2, ["a"])), self())
      assert FieldLock.holder(topic, "title").pid == self()

      # What the old process still does is its own business: its blur, its end
      # and its next focus leave the field where it is.
      assert :ok = FieldLock.release(topic, "title", old)
      assert :ok = FieldLock.release_all(topic, old)
      assert {:held, _} = FieldLock.acquire(topic, "title", on(@alice, page("a", 1)), old)
      Process.unlink(old)
      Process.exit(old, :kill)
      await_exit(old)
      assert %{pid: me} = FieldLock.holder(topic, "title")
      assert me == self()
      refute_received {:old, _message}
    end

    # It drops again before it was told whose page it is now, so it names the
    # first process both times.
    test "takes it from one it never learnt of, and never the other way round",
         %{topic: topic} do
      second = on(@alice, page("b", 2, ["a"]))
      third = on(@alice, page("c", 3, ["a"]))
      old = holds(topic, "title", second)

      assert :ok = FieldLock.acquire(topic, "title", third, self())
      assert {:held, %{pid: me}} = FieldLock.acquire(topic, "title", second, old)
      assert me == self()
    end

    test "is still refused what the person's other tab holds", %{topic: topic} do
      other = holds(topic, "title", on(@alice, page("other", 1)))

      for asker <- [
            @alice,
            on(@alice, page("b", 2)),
            on(@alice, page("b", 2, ["a"])),
            on(@bob, page("b", 2, ["other"]))
          ] do
        assert {:held, %{pid: ^other}} = FieldLock.acquire(topic, "title", asker, self())
      end
    end

    test "is refused a field whose holder never said which page it is on", %{topic: topic} do
      holder = holds(topic, "title", @alice)

      assert {:held, %{pid: ^holder}} =
               FieldLock.acquire(topic, "title", on(@alice, page("b", 2, ["a"])), self())
    end

    # The old process may still be saving what the taker has to see.
    test "yields to a takeover its earlier process is flushing for", %{topic: topic} do
      start(topic, flush_ms: 60_000)
      old = holds(topic, "title", on(@alice, page("a", 1)))
      taker = recorder(:taker)
      back = on(@alice, page("b", 2, ["a"]))
      assert FieldLock.returns_to?(FieldLock.holder(topic, "title"), back)
      assert :pending = FieldLock.takeover(topic, "title", @bob, taker)

      # And the page can tell, so it does not show the field as its own.
      assert {:held, %{pid: ^old, asked?: true} = held} =
               FieldLock.acquire(topic, "title", back, self())

      refute FieldLock.returns_to?(held, back)
      assert :ok = FieldLock.release_earlier(topic, back, nil)
      assert %{pid: ^old} = FieldLock.holder(topic, "title")

      FieldLock.flushed(topic, "title", old)
      assert_receive {:taker, {:lock_granted, ^topic, "title"}}
      assert %{user_id: "bob"} = FieldLock.holder(topic, "title")
    end

    test "frees what its earlier process holds besides the field it is in", %{topic: topic} do
      first = on(@alice, page("a", 1))
      back = on(@alice, page("b", 2, ["a"]))
      for field <- ~w(title excerpt slug), do: holds(topic, field, first)
      holds(topic, "seo_title", on(@alice, page("other", 1)))
      holds(topic, "path_alias", @bob)
      assert :ok = FieldLock.acquire(topic, "title", back, self())

      assert :ok = FieldLock.release_earlier(topic, back, "title")
      assert ~w(path_alias seo_title title) = topic |> FieldLock.locks() |> Map.keys()
      assert_receive {:field_locks, ^topic, locks} when map_size(locks) == 3

      # In none: its own process's fields are not an earlier one's.
      assert :ok = FieldLock.release_earlier(topic, back, nil)
      assert map_size(FieldLock.locks(topic)) == 3
    end

    test "is given what its earlier process asked to take over", %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holder = holds(topic, "title", @bob, :holder)
      other = holds(topic, "slug", @bob, :holder)
      old = recorder(:old)
      tab = recorder(:tab)
      assert :pending = FieldLock.takeover(topic, "title", on(@alice, page("a", 1)), old)
      assert :pending = FieldLock.takeover(topic, "slug", on(@alice, page("tab", 1)), tab)

      assert :ok = FieldLock.release_earlier(topic, on(@alice, page("b", 2, ["a"])), nil)
      FieldLock.flushed(topic, "title", holder)
      assert_receive {:lock_granted, ^topic, "title"}
      assert %{pid: me, page: %{nonce: "b"}} = FieldLock.holder(topic, "title")
      assert me == self()

      # Her other tab's stays its own.
      FieldLock.flushed(topic, "slug", other)
      assert_receive {:tab, {:lock_granted, ^topic, "slug"}}
      refute_received {:old, _message}
    end

    test "resuming passes the lock on as it stands, idle clock and all", %{topic: topic} do
      first = on(@alice, page("a", 1))
      back = on(@alice, page("b", 2, ["a"]))
      last = on(@alice, page("c", 3, ["b", "a"]))
      start(topic, idle_ms: 60_000, grace_ms: 60_000)
      old = holds(topic, "title", first)
      before = lock_state(topic).locks["title"]

      assert :ok = FieldLock.resume(topic, "title", back, self())
      now = lock_state(topic).locks["title"]
      assert now.pid == self()
      same = [:acquired_at, :last_keystroke_at, :idle_ref, :idle_timer]
      assert Map.take(now, same) == Map.take(before, same)
      assert :ok = FieldLock.resume(topic, "title", back, self())
      assert {:held, _} = FieldLock.resume(topic, "title", first, old)

      # From a process that is gone, too: its grace ends with it.
      middle = session()
      assert :ok = FieldLock.acquire(topic, "slug", back, middle)
      send(middle, :stop)
      %{gen: gen} = await_holder(topic, "slug", &(&1.grace_timer != nil))
      assert :ok = FieldLock.resume(topic, "slug", last, self())
      send(lock_pid(topic), {:grace_over, "slug", gen})
      assert %{pid: me} = FieldLock.holder(topic, "slug")
      assert me == self()

      # The clock is still the first one's.
      send(lock_pid(topic), {:idle_over, "title", before.idle_ref})
      refute Map.has_key?(FieldLock.locks(topic), "title")
    end

    test "resuming takes no field that is free, or somebody's", %{topic: topic} do
      back = on(@alice, page("b", 2, ["a"]))
      assert :free = FieldLock.resume(topic, "title", back, self())
      assert unregistered?(topic)

      other = holds(topic, "title", on(@alice, page("other", 1)))
      assert {:held, %{pid: ^other}} = FieldLock.resume(topic, "title", back, self())
      assert :free = FieldLock.resume(topic, "slug", back, self())
      assert ["title"] = topic |> FieldLock.locks() |> Map.keys()
    end

    test "frees the last one, and the record with it", %{topic: topic} do
      holds(topic, "title", on(@alice, page("a", 1)))
      assert :ok = FieldLock.release_earlier(topic, on(@alice, page("b", 2, ["a"])), nil)
      assert unregistered?(topic)
      assert :ok = FieldLock.release_earlier(topic, on(@alice, page("b", 2, ["a"])), nil)
    end

    test "is the one asked to flush from then on", %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holds(topic, "title", on(@alice, page("a", 1)))
      assert :ok = FieldLock.acquire(topic, "title", on(@alice, page("b", 2, ["a"])), self())

      assert :pending = FieldLock.takeover(topic, "title", @bob, recorder(:taker))
      assert_receive {:lock_flush, ^topic, "title"}
      refute_received {:old, _message}
    end
  end

  describe "the idle timeout" do
    test "a silent holder loses the field", %{topic: topic} do
      start(topic, idle_ms: 50)
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      assert_receive {:field_locks, ^topic, %{"title" => _}}

      assert_receive {:field_locks, ^topic, locks} when map_size(locks) == 0, 2_000
    end

    test "a keystroke restarts the clock: the timeout it replaced does nothing",
         %{topic: topic} do
      start(topic, idle_ms: 60_000)
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      assert_receive {:field_locks, ^topic, %{"title" => _}}
      %{idle_ref: first} = lock_state(topic).locks["title"]

      FieldLock.ping(topic, self())
      %{idle_ref: second} = lock_state(topic).locks["title"]
      assert second != first

      # The first timer fired just as the keystroke landed: its message is
      # already queued and cancelling it no longer helps.
      send(lock_pid(topic), {:idle_over, "title", first})
      assert %{"title" => %{user_id: "alice"}} = FieldLock.locks(topic)

      send(lock_pid(topic), {:idle_over, "title", second})
      assert_receive {:field_locks, ^topic, locks} when map_size(locks) == 0
    end

    test "ping/2 moves last_keystroke_at for every field the session holds", %{topic: topic} do
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      assert :ok = FieldLock.acquire(topic, "slug", @alice, self())
      before = FieldLock.locks(topic)
      Process.sleep(5)

      FieldLock.ping(topic, self())
      after_ping = FieldLock.locks(topic)

      for field <- ["title", "slug"] do
        assert DateTime.compare(
                 after_ping[field].last_keystroke_at,
                 before[field].last_keystroke_at
               ) ==
                 :gt
      end

      # Nobody else's clock moved.
      assert after_ping["title"].acquired_at == before["title"].acquired_at
    end
  end

  describe "takeover/4" do
    test "a free field is granted at once", %{topic: topic} do
      assert :ok = FieldLock.takeover(topic, "title", @bob, self())
      assert %{"title" => %{user_id: "bob"}} = FieldLock.locks(topic)
    end

    test "asks the holder to flush, then transfers on flushed/2", %{topic: topic} do
      holder = self()
      taker = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)

      assert :pending = FieldLock.takeover(topic, "title", @bob, taker)
      assert_receive {:lock_flush, ^topic, "title"}

      # Nothing moves until the holder answers.
      assert %{"title" => %{user_id: "alice"}} = FieldLock.locks(topic)

      FieldLock.flushed(topic, "title")

      assert_receive {:lock_taken, ^topic, "title", %{id: "bob", name: "Bob"}}
      assert_receive {:field_locks, ^topic, %{"title" => %{user_id: "bob", pid: ^taker}}}
      assert %{"title" => %{user_id: "bob"}} = FieldLock.locks(topic)
    end

    test "tells the taker with {:lock_granted, _, _}", %{topic: topic} do
      holder = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)

      assert :pending = FieldLock.takeover(topic, "title", @bob, self())
      FieldLock.flushed(topic, "title", holder)

      assert_receive {:lock_granted, ^topic, "title"}
    end

    test "a holder that does not answer is not waited for", %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holder = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)

      assert :pending = FieldLock.takeover(topic, "title", @bob, self())
      %{ref: ref} = lock_state(topic).pending["title"]
      refute_received {:lock_granted, _, _}

      send(lock_pid(topic), {:flush_timeout, "title", ref})
      assert_receive {:lock_granted, ^topic, "title"}
      assert %{"title" => %{user_id: "bob"}} = FieldLock.locks(topic)
    end

    test "the flush wait runs on a real clock", %{topic: topic} do
      start(topic, flush_ms: 50)
      assert :ok = FieldLock.acquire(topic, "title", @alice, session())

      assert :pending = FieldLock.takeover(topic, "title", @bob, self())
      assert_receive {:lock_granted, ^topic, "title"}, 2_000
    end

    test "a stale flush timeout does not grant a later takeover early", %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holder = session()
      bob = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)

      assert :pending = FieldLock.takeover(topic, "title", @bob, bob)
      %{ref: stale} = lock_state(topic).pending["title"]
      FieldLock.flushed(topic, "title", holder)
      assert_receive {:field_locks, ^topic, %{"title" => %{user_id: "bob"}}}

      assert :pending = FieldLock.takeover(topic, "title", %{id: "carol", name: "Carol"}, self())
      %{ref: current} = lock_state(topic).pending["title"]
      assert current != stale

      # The first takeover's timer fired as its flush answered.
      send(lock_pid(topic), {:flush_timeout, "title", stale})
      assert %{"title" => %{user_id: "bob"}} = FieldLock.locks(topic)
      refute_received {:lock_granted, _, _}

      send(lock_pid(topic), {:flush_timeout, "title", current})
      assert_receive {:lock_granted, ^topic, "title"}
      assert %{"title" => %{user_id: "carol"}} = FieldLock.locks(topic)
    end

    test "a holder released mid-flush keeps the field until its flush answers",
         %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holder = recorder(:alice)
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)

      assert :pending = FieldLock.takeover(topic, "title", @bob, self())
      assert :ok = FieldLock.release(topic, "title", holder)

      # The holder's text is still being saved: the taker waits for it, and
      # the field never sits free for anyone else (#2557).
      refute_receive {:lock_granted, ^topic, "title"}, 50
      assert %{"title" => %{user_id: "alice"}} = FieldLock.locks(topic)

      FieldLock.flushed(topic, "title", holder)
      assert_receive {:lock_granted, ^topic, "title"}
      assert %{"title" => %{user_id: "bob"}} = FieldLock.locks(topic)
      # She let go herself: nobody "took" it from her.
      refute_receive {:alice, {:lock_taken, _, _, _}}, 50
    end

    test "a holder released mid-flush whose flush never comes is settled by the timeout",
         %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holder = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      assert :pending = FieldLock.takeover(topic, "title", @bob, self())
      %{ref: ref} = lock_state(topic).pending["title"]
      assert :ok = FieldLock.release(topic, "title", holder)

      send(lock_pid(topic), {:flush_timeout, "title", ref})
      assert_receive {:lock_granted, ^topic, "title"}
      assert %{"title" => %{user_id: "bob"}} = FieldLock.locks(topic)
    end

    test "re-focusing a field released mid-flush takes the release back", %{topic: topic} do
      holder = recorder(:alice)
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      assert :pending = FieldLock.takeover(topic, "title", @bob, self())
      assert :ok = FieldLock.release(topic, "title", holder)
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)

      FieldLock.flushed(topic, "title", holder)
      assert_receive {:lock_granted, ^topic, "title"}
      assert_receive {:alice, {:lock_taken, ^topic, "title", %{id: "bob"}}}
    end

    test "a holder whose tab is gone is displaced at once — nothing to flush", %{topic: topic} do
      start(topic, grace_ms: 5_000)
      holder = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      send(holder, :stop)
      await_exit(holder)

      assert :ok = FieldLock.takeover(topic, "title", @bob, self())
      assert %{"title" => %{user_id: "bob"}} = FieldLock.locks(topic)
    end

    test "a second asker while the flush is pending is the one who gets it", %{topic: topic} do
      holder = session()
      first = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)

      assert :pending = FieldLock.takeover(topic, "title", @bob, first)
      assert :pending = FieldLock.takeover(topic, "title", %{id: "carol", name: "Carol"}, self())

      FieldLock.flushed(topic, "title", holder)
      assert_receive {:lock_granted, ^topic, "title"}
      assert %{"title" => %{user_id: "carol"}} = FieldLock.locks(topic)
    end

    test "a second asker is granted by the first asker's flush timeout", %{topic: topic} do
      start(topic, flush_ms: 60_000)
      assert :ok = FieldLock.acquire(topic, "title", @alice, session())

      assert :pending = FieldLock.takeover(topic, "title", @bob, session())
      %{ref: ref} = lock_state(topic).pending["title"]
      assert :pending = FieldLock.takeover(topic, "title", %{id: "carol", name: "Carol"}, self())

      send(lock_pid(topic), {:flush_timeout, "title", ref})
      assert_receive {:lock_granted, ^topic, "title"}
      assert %{"title" => %{user_id: "carol"}} = FieldLock.locks(topic)
    end

    test "a field released mid-flush is never granted to a third party, then taken without a flush",
         %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holder = session()
      bob = recorder(:bob)
      carol = recorder(:carol)
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)

      assert :pending = FieldLock.takeover(topic, "title", @bob, bob)
      %{ref: ref} = lock_state(topic).pending["title"]
      assert :ok = FieldLock.release(topic, "title", holder)

      # Carol arrives after the release, mid-flush: the field is not free.
      assert {:held, %{user_id: "alice"}} = FieldLock.acquire(topic, "title", @carol, carol)

      FieldLock.flushed(topic, "title", holder)
      assert_receive {:bob, {:lock_granted, ^topic, "title"}}

      # Now Bob holds it, and Bob's takeover timeout firing late displaces nobody.
      assert {:held, %{user_id: "bob"}} = FieldLock.acquire(topic, "title", @carol, carol)
      send(lock_pid(topic), {:flush_timeout, "title", ref})
      refute_receive {:carol, {:lock_taken, _, _, _}}, 50
      refute_receive {:bob, {:lock_taken, _, _, _}}, 10
      assert %{"title" => %{user_id: "bob"}} = FieldLock.locks(topic)
    end

    test "a takeover after a release mid-flush waits on the same flush", %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holder = session()
      bob = recorder(:bob)
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      assert :pending = FieldLock.takeover(topic, "title", @bob, bob)
      assert :ok = FieldLock.release(topic, "title", holder)

      # Not a free grant: the newest asker joins the flush in flight.
      assert :pending = FieldLock.takeover(topic, "title", @carol, self())
      refute_receive {:lock_granted, ^topic, "title"}, 50

      FieldLock.flushed(topic, "title", holder)
      assert_receive {:lock_granted, ^topic, "title"}
      assert %{"title" => %{user_id: "carol"}} = FieldLock.locks(topic)
    end

    test "a flush answered late by a former holder does not hand over the next holder's field",
         %{topic: topic} do
      start(topic, flush_ms: 60_000)
      alice = session()
      bob = recorder(:bob)
      assert :ok = FieldLock.acquire(topic, "title", @alice, alice)
      assert :pending = FieldLock.takeover(topic, "title", @bob, bob)
      FieldLock.flushed(topic, "title", alice)
      assert_receive {:bob, {:lock_granted, ^topic, "title"}}

      assert :pending = FieldLock.takeover(topic, "title", @carol, self())
      assert_receive {:bob, {:lock_flush, ^topic, "title"}}

      # Alice's answer, late or repeated: she no longer holds the field.
      FieldLock.flushed(topic, "title", alice)
      refute_receive {:lock_granted, ^topic, "title"}, 50
      assert %{"title" => %{user_id: "bob"}} = FieldLock.locks(topic)

      FieldLock.flushed(topic, "title", bob)
      assert_receive {:lock_granted, ^topic, "title"}
      assert %{"title" => %{user_id: "carol"}} = FieldLock.locks(topic)
    end

    test "a requester who has gone is not handed the field", %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holder = session()
      bob = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      assert :pending = FieldLock.takeover(topic, "title", @bob, bob)
      assert :ok = FieldLock.release(topic, "title", holder)

      send(bob, :stop)
      await_exit(bob)
      FieldLock.flushed(topic, "title", holder)

      # Nobody holds it and nobody waits: the record's process ends.
      assert unregistered?(topic)
    end

    test "release_all/2 by a requester withdraws its takeover", %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holder = recorder(:alice)
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      assert :pending = FieldLock.takeover(topic, "title", @bob, self())
      %{ref: ref} = lock_state(topic).pending["title"]

      assert :ok = FieldLock.release_all(topic, self())
      assert lock_state(topic).pending == %{}

      send(lock_pid(topic), {:flush_timeout, "title", ref})
      refute_receive {:lock_granted, ^topic, "title"}, 50
      refute_receive {:alice, {:lock_taken, _, _, _}}, 10
      assert %{"title" => %{user_id: "alice"}} = FieldLock.locks(topic)
    end

    test "release_all/2 mid-flush hands each waiting field over at once", %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holder = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      assert :ok = FieldLock.acquire(topic, "summary", @alice, holder)

      assert :pending = FieldLock.takeover(topic, "title", @bob, self())
      assert :ok = FieldLock.release_all(topic, holder)

      assert_receive {:lock_granted, ^topic, "title"}
      assert %{"title" => %{user_id: "bob"}} = locks = FieldLock.locks(topic)
      refute Map.has_key?(locks, "summary")
      assert lock_state(topic).pending == %{}
    end

    test "a holder that goes idle mid-flush hands the field to the waiting taker",
         %{topic: topic} do
      start(topic, flush_ms: 60_000, idle_ms: 60_000)
      assert :ok = FieldLock.acquire(topic, "title", @alice, session())
      assert :pending = FieldLock.takeover(topic, "title", @bob, self())

      %{idle_ref: idle_ref} = lock_state(topic).locks["title"]
      send(lock_pid(topic), {:idle_over, "title", idle_ref})

      assert_receive {:lock_granted, ^topic, "title"}
      assert %{"title" => %{user_id: "bob"}} = FieldLock.locks(topic)
    end

    test "a takeover of a gone holder supersedes one already waiting, and its timeout displaces nobody",
         %{topic: topic} do
      start(topic, flush_ms: 60_000, grace_ms: 60_000)
      holder = session()
      bob = recorder(:bob)
      carol = recorder(:carol)
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      assert :pending = FieldLock.takeover(topic, "title", @bob, bob)
      %{ref: ref} = lock_state(topic).pending["title"]

      send(holder, :stop)
      await_exit(holder)
      await_holder(topic, "title", &(&1.grace_timer != nil))

      assert :ok = FieldLock.takeover(topic, "title", @carol, carol)
      assert %{"title" => %{user_id: "carol"}} = FieldLock.locks(topic)
      assert lock_state(topic).pending == %{}

      send(lock_pid(topic), {:flush_timeout, "title", ref})
      refute_receive {:carol, {:lock_taken, _, _, _}}, 50
      refute_receive {:bob, {:lock_granted, _, _}}, 10
      assert %{"title" => %{user_id: "carol"}} = FieldLock.locks(topic)
    end

    test "the same user returning to a gone tab yields to a takeover already waiting",
         %{topic: topic} do
      start(topic, flush_ms: 60_000, grace_ms: 60_000)
      holder = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      assert :pending = FieldLock.takeover(topic, "title", @bob, self())

      send(holder, :stop)
      await_exit(holder)
      await_holder(topic, "title", &(&1.grace_timer != nil))

      returning = recorder(:alice)
      assert {:held, %{user_id: "bob"}} = FieldLock.acquire(topic, "title", @alice, returning)
      assert_receive {:lock_granted, ^topic, "title"}
      assert %{"title" => %{user_id: "bob"}} = FieldLock.locks(topic)
      refute_receive {:alice, {:lock_taken, _, _, _}}, 50
    end

    test "the same user returning to a gone tab gets the field when the waiting taker has gone too",
         %{topic: topic} do
      start(topic, flush_ms: 60_000, grace_ms: 60_000)
      holder = session()
      bob = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      assert :pending = FieldLock.takeover(topic, "title", @bob, bob)

      send(holder, :stop)
      await_exit(holder)
      send(bob, :stop)
      await_exit(bob)
      await_holder(topic, "title", &(&1.grace_timer != nil))

      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      assert %{"title" => %{user_id: "alice", pid: pid}} = FieldLock.locks(topic)
      assert pid == self()
    end

    test "a field released mid-flush is freed when the waiting takeover is withdrawn",
         %{topic: topic} do
      start(topic, flush_ms: 60_000)
      holder = session()
      bob = session()
      assert :ok = FieldLock.acquire(topic, "title", @alice, holder)
      assert :pending = FieldLock.takeover(topic, "title", @bob, bob)
      assert :ok = FieldLock.release(topic, "title", holder)

      # Bob leaves the editor: nobody waits any more, and Alice had let go.
      assert :ok = FieldLock.release_all(topic, bob)
      assert_receive {:field_locks, ^topic, locks} when map_size(locks) == 0
      FieldLock.flushed(topic, "title", holder)
      assert unregistered?(topic)
    end

    test "taking over a field you already hold is a no-op", %{topic: topic} do
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      assert :ok = FieldLock.takeover(topic, "title", @alice, self())
      assert %{"title" => %{user_id: "alice"}} = FieldLock.locks(topic)
    end

    test "a stray flushed/2 with nobody waiting changes nothing", %{topic: topic} do
      assert :ok = FieldLock.acquire(topic, "title", @alice, self())
      FieldLock.flushed(topic, "title")
      assert %{"title" => %{user_id: "alice"}} = FieldLock.locks(topic)
    end
  end

  describe "typing?/2" do
    test "is the 30-second window on the last keystroke" do
      now = ~U[2026-09-11 12:00:00Z]
      holder = %{last_keystroke_at: ~U[2026-09-11 11:59:40Z], acquired_at: now}
      assert FieldLock.typing?(holder, now)

      holder = %{holder | last_keystroke_at: ~U[2026-09-11 11:59:20Z]}
      refute FieldLock.typing?(holder, now)
    end
  end
end
