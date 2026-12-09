defmodule KilnCMS.Firing.Cache do
  @moduledoc """
  Two-tier read cache for fired artifacts (Kiln v2 — decision D9/D1).

  Tier 1 is in-BEAM ETS via Cachex (always on, started in the supervision tree).
  Tier 2 is an optional shared cache (Redis/Dragonfly) behind a config seam —
  **off by default** to honor the project's minimal-ops goal (D2). When a tier-2
  adapter is configured it would back-fill tier 1 on miss; none ships today.

  Keyed by `{org_id, document_type, document_id, surface}` — the tenant (epic
  #336) is part of the key so eviction and any tier-2 (Redis) sharing stay
  correct per site even though `document_id` (a UUID) is globally unique.

  Each body is also kept **already encoded as JSON**, under a companion key
  (`get_json/4`), for readers that hand a body to a client without looking
  inside it: a sync API page embeds up to 500 artifacts, and encoding them
  again on every request was most of its cost (#1713). `put/5` writes both
  entries in one ETS insert and `evict/3` drops both, so the JSON is always
  the encoding of the body beside it. Nothing writes the JSON on its own: a
  reader that encoded lazily and cached the result could put back the
  encoding of a body that a concurrent fire had already replaced.

  `put/5` stores the body as the artifact table gives it back: decoded from
  its own JSON, so string keys and no structs. A body cached straight from a
  fire and the same body cached from a table read are then the same term with
  the same encoding, which the artifact API's body-digest `ETag` relies on
  (#2463): a fire's map may carry atom keys or `DateTime`s, and a map of more
  than 32 keys encodes in an order that depends on what its keys are.

  ## Every node, and fills that straddle a fire (#3433)

  The cache is per node. An eviction (`evict/3`, on unpublish) reaches every
  node through `KilnCMS.Cache.ClusterBust.broadcast_in/2`, and a fire's
  write-through `put/5` is followed by `evict_elsewhere/3`, so no other node
  goes on serving the body the fire replaced until the TTL. Best effort, as
  `ClusterBust` says: a node that misses the message waits out the TTL.

  A read-through fill (`KilnCMS.Firing.Engine.read/4`, `Firing.Delivery`,
  `Firing.Sync`) takes `begin/0` before it reads the artifact table and
  stores through `fill/6`, which goes through `KilnCMS.Cache.FillGuard`: a
  fill that read before a re-fire's commit is served once and never stored
  over the re-fire's body. Both of the re-fire's writes mark the keys for
  that: `put/5` on the firing node (`FillGuard.put_marked/4`) and the
  eviction on every other (`FillGuard.bust/2`). The cache runs with
  `transactions: true`, which `FillGuard` needs.
  """
  import Cachex.Spec, only: [hook: 1]

  alias KilnCMS.Cache.ClusterBust
  alias KilnCMS.Cache.FillGuard

  @cache :kiln_cms_firing_cache
  @surfaces KilnCMS.Firing.Surfaces.all()
  @ttl :timer.minutes(60)

  # Hard cap on cached artifacts. Without it, fired bodies (documents × 3
  # surfaces) accumulate in BEAM memory forever. An evented LRW policy reclaims
  # ~10% once the cap is hit, mirroring `KilnCMS.Cache`. Two entries per
  # artifact (the body and its JSON), so this still holds 10,000 artifacts.
  @max_entries 20_000

  @doc "Cachex instance name (supervised in the application tree)."
  def cache_name, do: @cache

  @doc """
  Supervisor child spec for the firing cache, bounded to `#{@max_entries}`
  entries by an evented least-recently-written eviction policy. Used in place of
  a bare `{Cachex, ...}` child so fired artifacts can't grow memory without bound.
  """
  def child_spec(_arg) do
    # `transactions: true`: `KilnCMS.Cache.FillGuard` orders fills and busts
    # by transaction, in this instance's own lock queue.
    Supervisor.child_spec(
      {Cachex,
       name: @cache,
       transactions: true,
       hooks: [hook(module: Cachex.Limit.Evented, args: {@max_entries, [reclaim: 0.1]})]},
      id: __MODULE__
    )
  end

  @spec get(Ash.UUID.t(), atom(), Ash.UUID.t(), atom()) :: {:ok, map()} | :miss
  def get(org_id, document_type, document_id, surface) do
    case Cachex.get(@cache, key(org_id, document_type, document_id, surface)) do
      {:ok, nil} -> :miss
      {:ok, body} -> {:ok, body}
      _ -> :miss
    end
  end

  @doc """
  The cached body already encoded as JSON, for a response that embeds it
  verbatim (`Jason.Fragment`). `:miss` when the body is not cached or could
  not be encoded; the caller then reads the body and encodes it itself.
  """
  @spec get_json(Ash.UUID.t(), atom(), Ash.UUID.t(), atom()) :: {:ok, binary()} | :miss
  def get_json(org_id, document_type, document_id, surface) do
    case Cachex.get(@cache, json_key(org_id, document_type, document_id, surface)) do
      {:ok, json} when is_binary(json) -> {:ok, json}
      _ -> :miss
    end
  end

  @doc """
  Store the body a fire has just written. A writer's own value, not a fill:
  it also marks the keys (`FillGuard.put_marked/4`), so a read-through fill
  on this node that read the old row before the fire's commit cannot store
  that row over it afterwards. The fire's caller evicts every other node.
  """
  @spec put(Ash.UUID.t(), atom(), Ash.UUID.t(), atom(), map()) :: :ok
  def put(org_id, document_type, document_id, surface, body) do
    # Cachex honors `:expire`, not `:ttl` — the latter is silently ignored,
    # so entries would otherwise never expire (see KilnCMS.Cache).
    FillGuard.put_marked(
      @cache,
      entries(org_id, document_type, document_id, surface, body),
      expire: @ttl
    )
  end

  @doc "The token a read-through fill takes before it reads. Pass it to `fill/6`."
  @spec begin() :: integer()
  defdelegate begin, to: FillGuard

  @doc """
  Store a body a reader has just read from the artifact table, unless an
  eviction or a fire of this document ran at or after `began` (its
  `begin/0`, taken before the read): then the body is not stored, and the
  caller serves it once. Returns what `FillGuard.put_many/5` does.
  """
  @spec fill(Ash.UUID.t(), atom(), Ash.UUID.t(), atom(), map(), integer()) ::
          :stored | :discarded | :not_stored
  def fill(org_id, document_type, document_id, surface, body, began) do
    FillGuard.put_many(
      @cache,
      entries(org_id, document_type, document_id, surface, body),
      [expire: @ttl],
      began
    )
  end

  # Both entries in one insert, so no reader finds a body beside another
  # body's JSON.
  defp entries(org_id, document_type, document_id, surface, body) do
    {body, json} = normalize(body)

    [
      {key(org_id, document_type, document_id, surface), body},
      {json_key(org_id, document_type, document_id, surface), json}
    ]
  end

  @doc """
  Drop every cached artifact body. The blunt operator-facing primitive behind
  `KilnCMS.Cache.flush_delivery/0` and `mix kiln.cache.flush` (#483) — nothing on
  a write path should reach for it, since writes evict precisely.

  Returns the number of entries dropped, or `0` when the cache is disabled.
  """
  @spec clear() :: non_neg_integer()
  def clear, do: FillGuard.clear(@cache)

  @doc """
  Evict every surface for a document (on unpublish), on this node now and on
  every other node.
  """
  @spec evict(Ash.UUID.t(), atom(), Ash.UUID.t()) :: :ok
  def evict(org_id, document_type, document_id) do
    ClusterBust.broadcast_in(@cache, keys(org_id, document_type, document_id))
  end

  @doc """
  Evict every surface for a document on every node but this one: after a
  fire, whose `put/5` has just stored the new bodies here. The other nodes
  refill from the artifact table on their next read.
  """
  @spec evict_elsewhere(Ash.UUID.t(), atom(), Ash.UUID.t()) :: :ok
  def evict_elsewhere(org_id, document_type, document_id) do
    ClusterBust.broadcast_in_elsewhere(@cache, keys(org_id, document_type, document_id))
  end

  # Both entries of every surface: the body and its JSON.
  defp keys(org_id, document_type, document_id) do
    Enum.flat_map(@surfaces, fn surface ->
      [
        key(org_id, document_type, document_id, surface),
        json_key(org_id, document_type, document_id, surface)
      ]
    end)
  end

  # The body as a JSON round trip gives it back, and its encoding. A body that
  # cannot be encoded is kept as it is with `nil` beside it, which
  # `get_json/4` reads as a miss, so an older encoding is overwritten, never
  # left behind.
  defp normalize(body) do
    with {:ok, json} <- Jason.encode(body),
         {:ok, decoded} <- Jason.decode(json),
         {:ok, json} <- Jason.encode(decoded) do
      {decoded, json}
    else
      {:error, _} -> {body, nil}
    end
  end

  defp key(org_id, document_type, document_id, surface),
    do: {org_id, document_type, document_id, surface}

  defp json_key(org_id, document_type, document_id, surface),
    do: {:json, org_id, document_type, document_id, surface}
end
