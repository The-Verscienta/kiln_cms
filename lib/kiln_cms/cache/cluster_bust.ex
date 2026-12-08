defmodule KilnCMS.Cache.ClusterBust do
  @moduledoc """
  Makes a cache invalidation reach every node, not just the one that served the
  write (#739).

  `KilnCMS.Cache` is deliberately in-process (D2, `docs/resilient-delivery.md`):
  no Redis, no shared store. That is the right trade for content, where a stale
  entry is an out-of-date page and the safety-net TTL is the backstop. It is the
  wrong trade for two keys:

    * **code injection** (#490) — the cached struct carries the operator's
      `head_html` *and* the CSP sources that let it execute. The documented
      incident response for a bad snippet is "delete the row", and on a
      multi-node deployment every other node went on serving the script, under
      its widened policy, for up to five minutes.
    * **branding** — the cited precedent for that design, and the reason this
      covers both rather than diverging one key from the other. A stale logo is
      not an executing third-party script, but there is no reason for the two to
      behave differently and a good reason for a future per-org resolved-struct
      cache to inherit one mechanism.

  ## How

  A `Phoenix.PubSub` broadcast on `#{inspect(__MODULE__)}`'s topic, and a
  subscriber on every node that deletes (or puts) the named keys locally. The
  writing node *also* applies the change synchronously before broadcasting —
  see below.

  Three shapes: `broadcast/1` names keys to delete, `broadcast_put/1` names
  key/value pairs to write (#1079), and `broadcast_prefix/1` names a rule for
  finding keys to delete. The prefix shape exists because a prefix scan's
  matching keys differ per node, so there is nothing for the writer to
  enumerate (#1078).

  This is not a distributed cache and does not pretend to be. It is a best-effort
  "forget this key" signal: PubSub delivery is at-most-once, a node that is
  partitioned or booting misses it, and the TTL remains the guarantee. What it
  buys is that the *normal* case — an operator deleting a bad snippet on a
  healthy cluster — takes effect in milliseconds instead of minutes.

  ## Why the caller deletes locally too

  A broadcast is asynchronous even to the sending node's own subscriber, so a
  request that saves settings and immediately re-reads them could still see the
  old value. Deleting locally first makes the write's own node
  read-your-writes consistent. The broadcast then deletes the keys there a
  second time, which is harmless: if a read cached a key again in between, that
  entry is dropped too and the next read rebuilds it.

  That second delete is not what keeps a fill that read before the commit out
  of the cache: it can land before that fill stores. `KilnCMS.Cache.FillGuard`
  does that, on both ends: `broadcast_in/2` (#2972), and `broadcast/1`,
  `broadcast_prefix/1` and `broadcast_clear/0` for `KilnCMS.Cache`'s settings
  and published-content entries (#3431). One cache is not guarded yet, and
  the TTL is still its backstop:

    * `KilnCMS.Firing.Cache` artifact bodies are evicted on every node through
      `broadcast_in/2` and `broadcast_in_elsewhere/2` (#3433), with a plain
      delete: its read-through fills do not go through `FillGuard.put/6` yet,
      so a fill that straddles a re-fire can still store the old body on its
      node.

  ## Single-node deployments

  Cost nothing. `Phoenix.PubSub`'s default adapter broadcasts to local
  subscribers directly; with no other nodes connected there is no network
  traffic, and the one extra `Cachex.del` of an already-deleted key is a no-op.
  """
  use GenServer

  import KilnCMS.Cache.FillGuard, only: [is_bust_prefix: 1]

  alias KilnCMS.Cache.FillGuard

  @topic "kiln:cache_bust"

  @doc false
  def topic, do: @topic

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Delete `keys` on this node now, and ask every other node to do the same.

  Takes the keys rather than a name for the thing being invalidated, so the
  sender decides what a bust means and receivers stay dumb — a node running
  older code cannot misinterpret a key it does not recognise, it just deletes
  nothing.
  """
  @spec broadcast([String.t()]) :: :ok
  def broadcast(keys) when is_list(keys) do
    FillGuard.bust(KilnCMS.Cache.cache_name(), keys)

    Phoenix.PubSub.broadcast(KilnCMS.PubSub, @topic, {:bust_keys, keys})

    :ok
  end

  @doc """
  The sibling of `broadcast/1` for a key in a cache of its own: delete `keys` from
  the Cachex instance `cache` on this node now, and on every other node.

  For the caches that deliberately sit outside `KilnCMS.Cache` (the IP block list,
  #2242, and the host cache, #3194) but need the same cluster-wide "forget this"
  signal. Same guarantees as `broadcast/1`.

  Both ends delete through `KilnCMS.Cache.FillGuard.bust/2`, not `Cachex.del/2`,
  so a fill on that node that read before the write committed cannot store its
  value after the delete (#2972). `cache` must therefore be a fill-guarded
  instance, started with `transactions: true`. The message is unchanged, so a
  node on an earlier release still honors it with a plain delete.

  The one exception is `KilnCMS.Firing.Cache` (#3433), whose fills do not store
  through `FillGuard.put/6` yet: both ends delete its keys with a plain
  `Cachex.del/2`. A bust mark there would protect nothing, and a fire evicts
  on every node, so a re-fire wave would fill the uncapped mark store and the
  lock queues for nothing. Its marks go on together with its fill guarding.
  """
  @spec broadcast_in(atom(), [term()]) :: :ok
  def broadcast_in(cache, keys) when is_atom(cache) and is_list(keys) do
    delete_in(cache, keys)

    Phoenix.PubSub.broadcast(KilnCMS.PubSub, @topic, {:bust_cache_keys, cache, keys})

    :ok
  end

  @doc """
  `broadcast_in/2` for every node but this one: this node keeps what it has.

  For a write-through cache whose writer has just stored the new value itself
  (a fire's `KilnCMS.Firing.Cache.put/5`): busting it here as well would throw
  that value away and send the next local read to the database. The other
  nodes evict, and refill from the committed row on their next miss, rather
  than receive the value: a body crossing the cluster for every fire is
  traffic most nodes never read, and a bust cannot leave a node holding a
  value newer or older than the row.

  The message is `broadcast_in/2`'s, so a node on an earlier release honors
  it. It is sent past this node's own subscriber (`Phoenix.PubSub.broadcast_from/4`),
  so nothing here deletes, now or later.
  """
  @spec broadcast_in_elsewhere(atom(), [term()]) :: :ok
  def broadcast_in_elsewhere(cache, keys) when is_atom(cache) and is_list(keys) do
    message = {:bust_cache_keys, cache, keys}

    case Process.whereis(__MODULE__) do
      nil -> Phoenix.PubSub.broadcast(KilnCMS.PubSub, @topic, message)
      local -> Phoenix.PubSub.broadcast_from(KilnCMS.PubSub, local, @topic, message)
    end

    :ok
  end

  @doc """
  Write `entries` on this node now, and ask every other node to do the same.

  The sibling of `broadcast/1` for a value that must *move*, not merely vanish
  (#1079). Delivery ETags fold a per-org head-generation token; putting the new
  token everywhere is what makes a conditional GET stop returning 304 after a
  settings write.

  Each key lands in the instance that holds it, on both ends: the generation
  tokens and the last-known admin allowlist go to
  `KilnCMS.Cache.generation_cache_name/0` (#2502), everything else to
  `KilnCMS.Cache.cache_name/0`. The message is the one a node on the release
  before that sends and understands, so during a rolling deploy old and new
  nodes keep honoring each other's bumps and saves.

  Same guarantees as `broadcast/1`: best effort, at-most-once, TTL is the
  backstop. Receivers stay dumb — they put whatever pairs arrive.
  """
  @spec broadcast_put([{String.t(), term()}]) :: :ok
  def broadcast_put(entries) when is_list(entries) do
    put_routed(entries)

    Phoenix.PubSub.broadcast(KilnCMS.PubSub, @topic, {:put_keys, entries})

    :ok
  end

  @doc """
  Drop every key starting with `prefix` on this node, and ask every other node
  to do the same (#1078).

  The sibling of `broadcast/1` for a bust whose *keys* the sender cannot name.
  `KilnCMS.Cache.bust_all_feeds/1` drops one org's cached feed documents by
  prefix, and which keys match differs per node — a node that never served
  `/blog/category/news/feed.xml` has no key for it — so a key list broadcast
  from the writer would leave every other node's feeds untouched. That was the
  gap: turning full content off dropped the syndication *policy* on every node
  (`bust_feed_policy/1`, above) while the cached bodies rendered under the old
  policy survived everywhere but the writer.

  Receivers stay as dumb as they are for `broadcast/1`. This carries a string
  and a rule — "forget what starts with this" — not a name for the thing being
  invalidated, so a node running older code drops a message it does not
  recognise rather than guessing at one.

  Same guarantees as `broadcast/1`: best effort, at-most-once, TTL is the
  backstop.
  """
  @spec broadcast_prefix(String.t()) :: :ok
  def broadcast_prefix(prefix) when is_binary(prefix) do
    KilnCMS.Cache.drop_prefix(prefix)

    Phoenix.PubSub.broadcast(KilnCMS.PubSub, @topic, {:bust_prefix, prefix})

    :ok
  end

  @doc """
  Drop every key in `KilnCMS.Cache` on this node, and ask every other node to
  do the same (#1138).

  The sibling of `broadcast/1` for a full clear: a key list cannot express
  "everything", and `bust_published/0` stays node-local on purpose — its
  callers include a path that fires on every media download (#1137). The
  operator-facing purge (`flush_delivery/0`) is the one that must reach the
  whole cluster after a template deploy.

  Also clears `KilnCMS.Firing.Cache` on every node: both instances feed
  delivery, so emptying one and not the other leaves the site half-stale.

  The sender clears synchronously first (read-your-writes), then broadcasts
  with its node name so the local subscriber skips a redundant walk. Same
  best-effort / at-most-once / TTL-as-backstop posture as `broadcast/1`.
  """
  @spec broadcast_clear() :: :ok
  def broadcast_clear do
    clear_delivery_caches()
    notify_clear()
  end

  @doc false
  def notify_clear do
    Phoenix.PubSub.broadcast(KilnCMS.PubSub, @topic, {:bust_all, Node.self()})
    :ok
  end

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, @topic)
    {:ok, %{}}
  end

  @impl true
  def handle_info({:bust_keys, keys}, state) when is_list(keys) do
    FillGuard.bust(KilnCMS.Cache.cache_name(), keys)
    {:noreply, state}
  end

  def handle_info({:bust_cache_keys, cache, keys}, state) when is_atom(cache) and is_list(keys) do
    delete_in(cache, keys)
    {:noreply, state}
  end

  def handle_info({:put_keys, entries}, state) when is_list(entries) do
    put_routed(entries)
    {:noreply, state}
  end

  # Synchronous, and worth one line about why: this walks the keyspace, which is
  # more work than the key-list clause above and blocks the next bust behind it
  # — including a code-injection one, which is the one that matters most. It is
  # the same walk the writing node already does inline, and its callers are
  # settings and content-type writes, so the pile-up needs an operator saving in
  # a loop. A `Task` here would trade that for an unsupervised process in the
  # module whose whole job is being dependable.
  #
  # Only a prefix `FillGuard.bust_prefix/2` accepts (every sender's ends in
  # `:`); anything else falls to the catch-all below rather than raising here.
  def handle_info({:bust_prefix, prefix}, state) when is_bust_prefix(prefix) do
    KilnCMS.Cache.drop_prefix(prefix)
    {:noreply, state}
  end

  # Sender already cleared synchronously in `broadcast_clear/0`. Skipping the
  # origin keeps a full-cache walk off the critical path twice on one node.
  def handle_info({:bust_all, origin}, state) do
    if origin != Node.self(), do: clear_delivery_caches()
    {:noreply, state}
  end

  # A message this node's code does not understand is dropped, not crashed on:
  # during a rolling deploy the cluster runs two versions, and a subscriber that
  # dies on an unfamiliar payload would stop honouring the busts it *does*
  # understand for as long as it takes to restart.
  def handle_info(_other, state), do: {:noreply, state}

  # `broadcast_in/2`'s delete, on either end. A cache whose fills are not
  # guarded gets a plain delete and no marks (see `broadcast_in/2`); every
  # other one goes through `FillGuard.bust/2`.
  defp delete_in(cache, keys) do
    if cache == KilnCMS.Firing.Cache.cache_name(),
      do: Enum.each(keys, &Cachex.del(cache, &1)),
      else: FillGuard.bust(cache, keys)
  end

  defp put_routed(entries) do
    Enum.each(entries, fn {key, value} -> KilnCMS.Cache.put_routed(key, value) end)
  end

  # The generation store (`KilnCMS.Cache.generation_cache_name/0`) is left
  # alone on purpose (#2502).
  defp clear_delivery_caches do
    FillGuard.clear(KilnCMS.Cache.cache_name())
    KilnCMS.Firing.Cache.clear()
    :ok
  end
end
