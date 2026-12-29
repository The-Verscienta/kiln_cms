defmodule KilnCMS.Cache.FillGuard do
  @moduledoc """
  Keeps a cache fill that read before a write's commit from storing its value
  after that write's bust (#2972).

  A read-through cache fills in two steps: read the source, then put the
  answer. A write commits and then busts the key. When the commit and the bust
  both land between a fill's read and its put, the bust deletes nothing (the
  entry is not there yet), the put lands afterwards, and the value the write
  replaced stays cached until its TTL. For `KilnCMS.Security.IpBlocklist` that
  was a new block rule not enforced, or a removed one still enforced, for up to
  a minute on that node; for `KilnCMS.Cache.Hosts` a new custom domain cached
  as unresolvable, or an old one still resolving; for `KilnCMS.Cache` (#3431)
  a site setting for up to five minutes, or a page as it was before its last
  publish for up to an hour.

  ## How

  A fill takes `begin/0` **before** it reads, and stores through `put/5`
  instead of `Cachex.put/4`. A bust goes through `bust/2` (or `bust_prefix/2`,
  or `clear/1`) instead of `Cachex.del/2`.

    * `bust/2` deletes the keys, then records a mark, the monotonic time of
      the bust, for each of them, both inside one `Cachex.transaction/3` on
      the target cache.
    * `put/5` reads the key's mark (and the cache's whole-cache mark, and the
      mark of every prefix of the key that ends in `:`) inside a transaction on
      the same key of the same cache, and stores only when no mark is at or
      after the fill's `began`. Otherwise the value is **discarded**: still
      returned to the caller, never stored.
    * `bust_prefix/2` records a mark for the prefix in a transaction, then
      deletes every key that starts with it. The walk runs outside the
      transaction, so it never holds up the lock queue: a put ordered before
      the mark stored a key the walk then finds, and a put ordered after it
      sees the mark.
    * `clear/1` clears and records a whole-cache mark, in one transaction.

  The marks live in `KilnCMS.Cache.generation_cache_name/0`, under tuple keys
  that nothing else reads or routes, with a TTL of twice `window/0`.

  ## Why that is enough

  Every transaction on one Cachex instance runs, one at a time, in that
  instance's lock queue process, so a bust's delete-and-mark and a fill's
  check-and-put on the same cache are ordered one before the other. A bust
  runs after its write committed. For a fill whose read began before that
  commit:

    * check-and-put first: the value is stored, and the bust's delete, which
      comes after, removes it;
    * delete-and-mark first: the mark is at or after the fill's `began` (the
      fill began before the commit, the bust ran after it), so the fill
      discards. Equal times discard too.

  And a fill that began after the mark read after the commit, so its value is
  current and is stored. A fill older than `window/0` is discarded whatever
  the marks say: marks expire after twice the window, so a fill that slow could
  otherwise miss the mark that should have stopped it.

  A remote node applies the same `bust/2` when the cluster message reaches it
  (`KilnCMS.Cache.ClusterBust`), so the argument holds there from the moment
  the message lands. A node that never gets the message waits out the TTL, as
  before.

  ## Values built from other cached values

  Some busts name a value and another built from it (a site's type registry
  and its exported schema). Reads don't go through the lock queue, so while a
  bust runs, a fill of the second can still read the first from the cache.
  That is why the mark's time is taken after the last delete: a fill that
  could still find a deleted entry began before the mark, and is discarded.
  Busts in separate calls have to name the source first, for the same reason.
  `bust_prefix/2` marks before it deletes (its walk runs outside the
  transaction), so no key may be built from another under the same prefix.

  ## What it does not do

  The request whose fill straddled the bust is still answered with the value
  it read. So can be any request that read the old value concurrently: it is
  served once, and not stored. The next miss reads the committed data.

  ## How many marks

  A mark is a small tuple key in an uncapped store, for twice the window.
  Content writes leave the most: `KilnCMS.Cache.bust/3` marks every locale
  times both published shapes per written record, so a bulk write of `n`
  records leaves `n × locales × 2` marks for ten minutes. A prefix bust or a
  clear leaves one.

  The largest such wave is a re-fire: `KilnCMS.Firing.FireWorker` and
  `KilnCMS.Firing.RefireWorker` call `KilnCMS.Cache.bust/3` (or, in a wave a
  withdrawal started, `KilnCMS.Cache.bust_everywhere/3`) once per fired
  document, so a sweep that re-fires `n` documents leaves `n × locales × 2`
  marks for ten minutes, and runs `n` bust transactions through the content
  cache's lock queue, where every content fill's check-and-put also waits.
  Each fired document also marks its artifact keys (two per surface) in
  `KilnCMS.Firing.Cache`, on this node through `put_marked/4` and on every
  other node through the eviction, again for ten minutes.

  ## It fails open

  Every function here is total, bar `bust_prefix/2`'s refusal of a malformed
  prefix (a caller's bug, not an outage). When the lock queue or the mark
  store is down or restarting, `put/5` stores nothing and returns
  `:not_stored` (the caller still has its value), and `bust/2`,
  `bust_prefix/2` and `clear/1` still delete. A cache outage makes a fill
  uncached, never an error.

  So a mark store that is down makes every `KilnCMS.Cache` fill uncached for
  as long as it is down: settings and published content are read from the
  database on every request (more load, never a stale answer).

  A bust that deleted but could not write its mark cannot stop a fill already
  in flight: that fill may still store the old value, which then lasts until
  the TTL, as it did before this guard. Such a bust logs a warning and emits
  `[:kiln_cms, :cache, :bust_unmarked]` (below).

  ## A write-through writer

  `KilnCMS.Firing.Cache` is filled two ways: by reads (`put_many/5`, a body
  and its JSON together) and by a fire, which stores the body it just wrote
  instead of busting (#3433). The fire's put goes through `put_marked/4`,
  which marks its keys as a bust would, so a read that began before the
  fire's commit is discarded rather than stored over the new body. Its
  evictions, on this node and every other, go through `bust/2` as above.

  ## Rules for callers

    * The cache must be started with `transactions: true`. `Cachex.transaction/3`
      would turn it on anyway, silently; the child spec says so instead.
    * Never call this from inside another cache's transaction (or a
      `Cachex.get_and_update/3` callback): a process already in a transaction
      skips the lock queue, so the ordering above no longer holds.
    * Every put and every delete of a guarded key goes through here.
      `KilnCMS.Cache.FillGuardSourceTest` scans `lib/` for a raw
      `Cachex.put/del/clear` on a guarded cache.

  Cost: a cache hit is unchanged. A miss and a bust are each one call to the
  cache's lock queue.

  A discarded fill emits `[:kiln_cms, :cache, :fill_discarded]` with
  `%{count: 1}` and `%{cache: name, reason: :busted | :too_old}`, and a
  `:too_old` one also logs a warning: a fill that slow is worth a look. A bust or
  clear that left no mark emits `[:kiln_cms, :cache, :bust_unmarked]` with
  `%{count: 1}` and `%{cache: name, reason: :mark_failed | :queue_unavailable}`.
  """

  require Logger

  @window :timer.minutes(5)
  @mark_ttl 2 * @window

  @doc """
  How long a fill may run and still be stored, in milliseconds. A fill whose
  `begin/0` is older than this is discarded.
  """
  @spec window() :: pos_integer()
  def window, do: @window

  @doc """
  True for a prefix `bust_prefix/2` accepts: a non-empty string ending in
  `:`, the separator `put/5` splits a key's prefixes at.
  """
  defguard is_bust_prefix(prefix)
           when is_binary(prefix) and byte_size(prefix) > 0 and
                  binary_part(prefix, byte_size(prefix) - 1, 1) == ":"

  @doc "The token a fill takes before it reads. Pass it to `put/5`."
  @spec begin() :: integer()
  def begin, do: System.monotonic_time()

  @doc """
  Store `value` under `key` in `cache` (with `Cachex.put/4`'s `opts`) unless a
  bust of `key`, a prefix bust of a prefix of `key`, or a clear of `cache`,
  ran at or after `began`.

  Returns `:stored`, `:discarded` (busted, or older than `window/0`), or
  `:not_stored` (the cache or its mark store could not be reached). Never
  raises or exits. `marks` names the mark store, for tests.
  """
  @spec put(atom(), term(), term(), keyword(), integer(), atom()) ::
          :stored | :discarded | :not_stored
  def put(cache, key, value, opts, began, marks \\ marks())
      when is_atom(cache) and is_integer(began),
      do: guarded_store(cache, [key], {:put, key, value}, opts, {began, marks})

  @doc """
  `put/6` for entries that must be stored together or not at all: every
  key's marks are checked, and the entries go in with one
  `Cachex.put_many/3`, so no reader finds one of them beside another fill's
  sibling (`KilnCMS.Firing.Cache` keeps a body and its JSON this way, #3433).
  A bust of any one of the keys discards them all.

  Same returns, and same totality, as `put/6`.
  """
  @spec put_many(atom(), [{term(), term()}], keyword(), integer(), atom()) ::
          :stored | :discarded | :not_stored
  def put_many(cache, entries, opts, began, marks \\ marks())
      when is_atom(cache) and is_list(entries) and is_integer(began) do
    keys = Enum.map(entries, &elem(&1, 0))
    guarded_store(cache, keys, {:put_many, entries}, opts, {began, marks})
  end

  @doc """
  Whether a bust or clear that reaches `key` has run at or after `began`:
  what a reader handed someone else's fill asks before trusting it. `false`
  when the mark store cannot be read. Never raises or exits.
  """
  @spec busted?(atom(), term(), integer(), atom()) :: boolean()
  def busted?(cache, key, began, marks \\ marks()) when is_atom(cache) and is_integer(began),
    do: guarded(fn -> marked_verdict(cache, [key], began, marks) end) == {:discarded, :busted}

  defp guarded_store(cache, keys, write, opts, guard) do
    check_and_put = fn -> check_and_put(cache, keys, write, opts, guard) end

    case guarded(fn -> Cachex.transaction(cache, keys, check_and_put) end) do
      {:ok, :stored} ->
        :stored

      {:ok, {:discarded, reason}} ->
        if reason == :too_old,
          do:
            Logger.warning(
              "FillGuard: a fill of #{inspect(cache)} outlived the window; not stored"
            )

        :telemetry.execute([:kiln_cms, :cache, :fill_discarded], %{count: 1}, %{
          cache: cache,
          reason: reason
        })

        :discarded

      _not_stored ->
        :not_stored
    end
  end

  @doc """
  A writer's own value, not a fill: store `entries` in `cache` and mark their
  keys, in one transaction, so a fill already in flight for one of them,
  which read before this write, cannot store what it read over it.

  For a write-through cache whose writer stores the new value itself rather
  than busting (a fire's `KilnCMS.Firing.Cache.put/5`, #3433). Without the
  mark, a fill that read the old row before the write's commit, and put after
  the write's own put, would leave the old value cached with nothing to
  evict it: `bust/2` is never called on that node.

  Always stores, even when the marks cannot be written; that write is then
  reported as a bust that left no mark. Returns `:ok`. `marks` names the mark
  store, for tests.
  """
  @spec put_marked(atom(), [{term(), term()}], keyword(), atom()) :: :ok
  def put_marked(cache, entries, opts, marks \\ marks())
      when is_atom(cache) and is_list(entries) do
    keys = Enum.map(entries, &elem(&1, 0))

    result =
      guarded(fn ->
        Cachex.transaction(cache, keys, fn ->
          now = System.monotonic_time()
          marked? = Enum.all?(keys, &mark(marks, mark_key(cache, &1), now))
          {:stored, marked?, match?({:ok, true}, Cachex.put_many(cache, entries, opts))}
        end)
      end)

    case result do
      {:ok, {:stored, true, _stored?}} ->
        :ok

      {:ok, {:stored, false, _stored?}} ->
        unmarked(cache, :mark_failed)
        :ok

      _queue_unavailable ->
        # No transaction holds these keys while the queue is down, so the
        # write needs no queue (see `delete_each/1`).
        guarded(fn -> Cachex.put_many(cache, entries, opts) end)
        unmarked(cache, :queue_unavailable)
        :ok
    end
  end

  @doc """
  Forget `keys` in `cache` on this node, and stop any fill already in flight
  for one of them from storing what it read.

  Always deletes, even when the marks cannot be written; that bust is then
  reported (see the moduledoc) and cannot stop a fill already in flight.
  Returns `:ok`. `marks` names the mark store, for tests.
  """
  @spec bust(atom(), [term()], atom()) :: :ok
  def bust(cache, keys, marks \\ marks()) when is_atom(cache) and is_list(keys) do
    _marked = try_bust(cache, keys, marks)
    :ok
  end

  @doc """
  `bust/3`, answering whether its marks were written: `:unmarked` means the
  keys are deleted but a fill already in flight may still store what it read.
  """
  @spec try_bust(atom(), [term()], atom()) :: :marked | :unmarked
  def try_bust(cache, keys, marks \\ marks()) when is_atom(cache) and is_list(keys) do
    result =
      guarded(fn ->
        Cachex.transaction(cache, keys, fn ->
          # The time is taken after the last delete (moduledoc, "Values built
          # from other cached values").
          Enum.each(keys, &Cachex.del(cache, &1))
          now = System.monotonic_time()
          {:deleted, Enum.all?(keys, &mark(marks, mark_key(cache, &1), now))}
        end)
      end)

    case result do
      {:ok, {:deleted, true}} ->
        :marked

      {:ok, {:deleted, false}} ->
        unmarked(cache, :mark_failed)

      _queue_unavailable ->
        Enum.each(keys, &guarded(fn -> Cachex.del(cache, &1) end))
        unmarked(cache, :queue_unavailable)
    end
  end

  @doc """
  Forget every key in `cache` that starts with `prefix`, on this node, and stop
  any fill already in flight for one of them from storing what it read.

  `prefix` must end in `:` (`is_bust_prefix/1`): a fill checks the prefixes of
  its key that end there, so a prefix cut anywhere else would mark nothing a
  fill reads. Anything else raises `ArgumentError`. A key that is not a string
  never matches.

  Always deletes, even when the mark cannot be written; that bust is then
  reported and cannot stop a fill already in flight. Walks the cache's
  keyspace, so no caller should run it with a database transaction open.
  Returns `:ok`. `marks` names the mark store, for tests.
  """
  @spec bust_prefix(atom(), String.t(), atom()) :: :ok
  def bust_prefix(cache, prefix, marks \\ marks()) do
    _marked = try_bust_prefix(cache, prefix, marks)
    :ok
  end

  @doc "`bust_prefix/3`, answering whether its mark was written, as `try_bust/3` does."
  @spec try_bust_prefix(atom(), String.t(), atom()) :: :marked | :unmarked
  def try_bust_prefix(cache, prefix, marks \\ marks())

  def try_bust_prefix(cache, prefix, marks) when is_atom(cache) and is_bust_prefix(prefix) do
    result =
      guarded(fn ->
        Cachex.transaction(cache, [], fn ->
          {:marked, mark(marks, prefix_key(cache, prefix), System.monotonic_time())}
        end)
      end)

    # After the mark, outside the transaction (moduledoc).
    delete_prefixed(cache, prefix)

    case result do
      {:ok, {:marked, true}} -> :marked
      {:ok, {:marked, false}} -> unmarked(cache, :mark_failed)
      _queue_unavailable -> unmarked(cache, :queue_unavailable)
    end
  end

  def try_bust_prefix(_cache, prefix, _marks) do
    raise ArgumentError, "a bust prefix must end in \":\", got: #{inspect(prefix)}"
  end

  @doc """
  Empty `cache` on this node, and stop every fill already in flight for it
  from storing what it read.

  Always clears, even when the mark cannot be written; that clear is then
  reported and cannot stop a fill already in flight. Returns the number of
  entries it removed (`0` when the cache could not be reached). `marks`
  names the mark store, for tests.
  """
  @spec clear(atom(), atom()) :: non_neg_integer()
  def clear(cache, marks \\ marks()) when is_atom(cache) do
    result =
      guarded(fn ->
        Cachex.transaction(cache, [], fn ->
          # Marked after the clear, as in `try_bust/3`.
          count = cleared_count(Cachex.clear(cache))
          {:cleared, mark(marks, all_key(cache), System.monotonic_time()), count}
        end)
      end)

    case result do
      {:ok, {:cleared, true, count}} ->
        count

      {:ok, {:cleared, false, count}} ->
        unmarked(cache, :mark_failed)
        count

      _queue_unavailable ->
        count = delete_each(cache)
        unmarked(cache, :queue_unavailable)
        count
    end
  end

  defp cleared_count({:ok, count}) when is_integer(count), do: count
  defp cleared_count(_error), do: 0

  # Runs inside the lock queue, like `check_and_put/5`: Cachex calls only.
  defp mark(marks, mark_key, at),
    do: match?({:ok, true}, Cachex.put(marks, mark_key, at, expire: @mark_ttl))

  # A bust that deleted but left no mark. A fill in flight for its keys can
  # still store what it read, until the TTL; say so where an operator looks.
  defp unmarked(cache, reason) do
    Logger.warning("FillGuard: a bust of #{inspect(cache)} deleted but left no mark (#{reason})")

    :telemetry.execute([:kiln_cms, :cache, :bust_unmarked], %{count: 1}, %{
      cache: cache,
      reason: reason
    })

    :unmarked
  end

  # `Cachex.clear/1` runs as a transaction itself, so without the lock queue
  # the fallback deletes key by key, which needs no queue for a key no
  # transaction holds. Returns how many keys it found.
  defp delete_each(cache) do
    case guarded(fn -> Cachex.keys(cache) end) do
      {:ok, keys} ->
        Enum.each(keys, &guarded(fn -> Cachex.del(cache, &1) end))
        length(keys)

      _cache_down ->
        0
    end
  end

  # `is_binary/1` is load-bearing: not every cached key is a string (the
  # point-in-time artifact reads cache under a tuple key). A failure to
  # enumerate is logged, without the prefix (it is part of a key): silently
  # not busting would keep serving what the write replaced.
  defp delete_prefixed(cache, prefix) do
    case guarded(fn -> Cachex.keys(cache) end) do
      {:ok, keys} ->
        keys
        |> Enum.filter(&(is_binary(&1) and String.starts_with?(&1, prefix)))
        |> Enum.each(&guarded(fn -> Cachex.del(cache, &1) end))

      other ->
        Logger.warning(
          "FillGuard: could not enumerate #{inspect(cache)} for a prefix bust: " <>
            inspect(error_reason(other))
        )
    end
  end

  defp error_reason({:error, reason}) when is_atom(reason), do: reason
  defp error_reason(_other), do: :unknown

  # Runs in the cache's lock queue process: Cachex calls only, nothing that
  # can throw or exit (the queue rescues an exception, but an exit or a throw
  # would take it down).
  defp check_and_put(cache, keys, write, opts, {began, marks}) do
    case verdict(cache, keys, began, marks) do
      :fresh -> store(cache, write, opts)
      {:discarded, _reason} = discarded -> discarded
      :unknown -> :not_stored
    end
  end

  defp store(cache, {:put, key, value}, opts),
    do: stored(Cachex.put(cache, key, value, opts))

  defp store(cache, {:put_many, entries}, opts),
    do: stored(Cachex.put_many(cache, entries, opts))

  defp stored({:ok, true}), do: :stored
  defp stored(_error), do: :not_stored

  defp verdict(cache, keys, began, marks) do
    if System.monotonic_time() - began > System.convert_time_unit(@window, :millisecond, :native),
      do: {:discarded, :too_old},
      else: marked_verdict(cache, keys, began, marks)
  end

  # A mark store that cannot be read proves nothing either way: `:unknown`.
  defp marked_verdict(cache, keys, began, marks) do
    mark_keys =
      [all_key(cache) | Enum.flat_map(keys, &[mark_key(cache, &1) | prefix_keys(cache, &1)])]

    case read_marks(marks, mark_keys, []) do
      {:ok, at} ->
        if Enum.any?(at, &busted_since?(&1, began)),
          do: {:discarded, :busted},
          else: :fresh

      :error ->
        :unknown
    end
  end

  defp read_marks(_marks, [], acc), do: {:ok, acc}

  defp read_marks(marks, [mark_key | rest], acc) do
    case Cachex.get(marks, mark_key) do
      {:ok, at} -> read_marks(marks, rest, [at | acc])
      _mark_store_down -> :error
    end
  end

  # The mark keys of every prefix of `key` that ends in `:`, the only prefixes
  # `bust_prefix/2` accepts. A key that is not a string has none.
  defp prefix_keys(cache, key) when is_binary(key) do
    for {at, _length} <- :binary.matches(key, ":"),
        do: prefix_key(cache, binary_part(key, 0, at + 1))
  end

  defp prefix_keys(_cache, _key), do: []

  defp busted_since?(nil, _began), do: false
  defp busted_since?(at, began), do: at >= began

  defp marks, do: KilnCMS.Cache.generation_cache_name()

  defp mark_key(cache, key), do: {:fill_mark, cache, key}
  defp all_key(cache), do: {:fill_mark_all, cache}
  defp prefix_key(cache, prefix), do: {:fill_mark_prefix, cache, prefix}

  # The boundary with Cachex's processes. A lock queue that is down or
  # restarting exits the caller (its call has no timeout to fall back on), and
  # a cache that is not running returns an error; either way the fill is left
  # uncached and the bust falls back to a plain delete, rather than a cache
  # outage failing the request that asked.
  defp guarded(fun) do
    fun.()
  rescue
    error ->
      # The exception's type only: its message can carry a cache key.
      Logger.warning("FillGuard: a cache call raised #{inspect(error.__struct__)}")
      {:error, :raised}
  catch
    :exit, _reason -> {:error, :exited}
  end
end
