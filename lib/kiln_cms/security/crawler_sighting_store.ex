defmodule KilnCMS.Security.CrawlerSightingStore do
  @moduledoc """
  The shared store behind `KilnCMS.CrawlerVerification.listing_overdue?/3`
  (#2852): when the instance first saw a search-engine claim from a client
  outside the engine's published list, in
  `KilnCMS.Security.CrawlerSighting`'s Postgres table.

  ## One statement, and why it is raw SQL

  `record/5` is a single upsert that records a sighting and reads it back:

      INSERT ... ON CONFLICT (key_hash, engine)
        DO UPDATE SET expires_at = <now + ttl>
      RETURNING first_seen_at

  A live row keeps its `first_seen_at`, so a later question never moves a
  sighting; a lapsed row the prune has not reached yet starts again, as an
  entry idle past its TTL would. It goes through `KilnCMS.Repo.query/3`, as
  `KilnCMS.Accounts.ThrottleStore` does, for the same two reasons:

    * **The time comes from the database clock** (`clock_timestamp()`), so
      every node records the same first sighting, whatever its own clock.
    * **It is on the request path** of a 404, once per client per cache
      refresh (`CrawlerVerification`'s node-local cache absorbs the rest):
      one round trip, no changeset.

  ## The per-network cap (#3504)

  One network (an IPv4 `/16` or an IPv6 `/48`,
  `KilnCMS.Security.Cidr.network_block/1`) can hold at most `cap` **live**
  rows per engine. Its `network_hash` reaches the table the same way the
  client key does — `KilnCMS.Keys.ClientDigest.digest/1` of the network's
  CIDR string, never the network in the clear. A new client in a network
  already at its cap does not get a fresh `first_seen_at`: it inherits the
  **earliest live** `first_seen_at` of that network and engine, so the
  network is counted once *it* (not each address) is past grace, and a
  spoofer who fills a `/16` cannot make every further address restart the
  grace clock. The count and the earliest are read-only subqueries inside
  the one `INSERT` — no second statement and no second write.

  The cap is **best-effort**, not exact. The count is read under `READ
  COMMITTED`, so a burst of inserts into one network that race each other
  can each see the same pre-burst count and all take the fresh-`first_seen`
  branch: a simultaneous burst can admit up to about one extra fresh row per
  in-flight connection before the network settles at its cap. This errs
  open (toward *not* over-counting a network), in keeping with everything
  else here, and never under-counts a genuine spoofer past grace.

  ## Never inside a transaction

  A sighting recorded inside a transaction would vanish with its rollback, so
  `record/5` answers `{:unavailable, :in_transaction}` there rather than
  write. The caller treats that like any other unavailable store.

  ## When the database cannot answer

  `record/5` answers `{:unavailable, reason}`, and never raises, for no
  connection, no sandbox owner (tests), a timeout or Postgres refusing the
  statement (the table missing during a rolling deploy among them). What
  that means for the guard is the caller's policy, and so are the error log
  (at most once a minute per node), the telemetry event and the retry
  backoff that report and pace it: see `KilnCMS.CrawlerVerification`'s
  "List-only evidence". This module logs nothing itself, so the test seams
  that share `shared/1` stay quiet.

  ## The client is stored as an HMAC

  A client key reaches the table only as `KilnCMS.Keys.ClientDigest.digest/1`
  of itself (#3501), an HMAC-SHA256 under a key derived from
  `secret_key_base`, because the IPv4 space is small enough that a plain
  SHA-256 in a `pg_dump` would name every address. Rotating the secret
  restarts every sighting's grace; see that moduledoc.
  """

  alias KilnCMS.Keys.ClientDigest
  alias KilnCMS.Repo

  # Short: this runs on a 404's request path, and an unanswered store only
  # leaves a claim exempt.
  @timeout 1_000

  # A prune deletes in batches this size, capped per run; the next run takes
  # the rest.
  @prune_batch 10_000
  @prune_max_batches 100

  # The default cap `record/4` applies, mirroring the `:listing_network_cap`
  # default in `KilnCMS.CrawlerVerification`; the request path passes it
  # through `record/5` explicitly.
  @default_network_cap 256

  # $1 key_hash, $2 engine, $3 ttl_ms, $4 network_hash, $5 cap.
  #
  # The inserted `first_seen_at` is the database clock now, UNLESS this
  # network already holds `cap` or more LIVE rows for this engine, in which
  # case the new row inherits the network's earliest live `first_seen_at`
  # (or now, if somehow none is live) so it is counted on the network's
  # clock, not its own. The count and the min are read-only subqueries: one
  # statement, one write. On conflict a live row keeps its own
  # `first_seen_at`. A lapsed row re-entering takes the computed value only
  # when it is newer than the row's own (older) `first_seen_at`; since a lapsed
  # row's `first_seen_at` is always past its TTL, this path never hands out a
  # fresh grace clock — it only ever errs toward counting.
  @record_sql """
  INSERT INTO crawler_sightings AS s (key_hash, network_hash, engine, first_seen_at, expires_at)
  SELECT $1::bytea, $4::bytea, $2::text,
    CASE WHEN (SELECT count(*) FROM crawler_sightings c
               WHERE c.network_hash = $4 AND c.engine = $2 AND c.expires_at > n.at) >= $5::int
         THEN COALESCE((SELECT min(c.first_seen_at) FROM crawler_sightings c
                        WHERE c.network_hash = $4 AND c.engine = $2 AND c.expires_at > n.at), n.at)
         ELSE n.at END,
    n.at + $3::bigint * interval '1 millisecond'
  FROM (SELECT clock_timestamp() AT TIME ZONE 'UTC' AS at) AS n
  ON CONFLICT (key_hash, engine) DO UPDATE SET
    network_hash = EXCLUDED.network_hash,
    first_seen_at = CASE WHEN s.expires_at < EXCLUDED.first_seen_at
                         THEN EXCLUDED.first_seen_at ELSE s.first_seen_at END,
    expires_at = EXCLUDED.expires_at
  RETURNING floor(extract(epoch FROM s.first_seen_at) * 1000)::bigint
  """

  @doc """
  Records that `engine`'s claim from client `key` (in network `network_key`,
  an IPv4 `/16` or IPv6 `/48` string, or `nil`) was seen now, unless a live
  sighting exists, and answers the first sighting as `{:ok, unix_ms}` (wall
  clock, milliseconds). Moves the sighting's expiry to `ttl_ms` from now
  either way.

  `cap` bounds how many live rows one network may create per engine
  (`record/4` applies `#{@default_network_cap}`): a client in a network
  already at its cap inherits the network's earliest live `first_seen_at`
  rather than starting a fresh grace clock. See the moduledoc; the cap is
  best-effort under concurrency. A `nil` `network_key` is counted against no
  network (it matches no other row), so it always gets a fresh sighting.

  `{:unavailable, reason}` when the database cannot answer or inside a
  transaction; never raises.
  """
  @spec record(String.t(), String.t() | nil, atom(), pos_integer(), pos_integer()) ::
          {:ok, integer()} | {:unavailable, term()}
  def record(key, network_key, engine, ttl_ms, cap \\ @default_network_cap)
      when is_binary(key) and (is_binary(network_key) or is_nil(network_key)) and is_atom(engine) and
             is_integer(ttl_ms) and ttl_ms > 0 and is_integer(cap) and cap > 0 do
    if Repo.in_transaction?(),
      do: {:unavailable, :in_transaction},
      else:
        shared_record(
          key_hash(key),
          network_hash(network_key),
          Atom.to_string(engine),
          ttl_ms,
          cap
        )
  end

  defp shared_record(hash, network_hash, engine, ttl_ms, cap) do
    case shared(fn ->
           Repo.query!(@record_sql, [hash, engine, ttl_ms, network_hash, cap], timeout: @timeout)
         end) do
      {:ok, %{rows: [[first_seen_ms]]}} -> {:ok, first_seen_ms}
      {:unavailable, _reason} = unavailable -> unavailable
    end
  end

  # A network key is stored as the same HMAC as a client key; `nil` stays
  # `nil` (no network, counted against nothing).
  defp network_hash(nil), do: nil
  defp network_hash(network_key) when is_binary(network_key), do: key_hash(network_key)

  @doc """
  Deletes every sighting past its `expires_at`. Returns how many went.

  Run by `KilnCMS.Security.CrawlerSighting`'s scheduled `:prune` action.
  """
  @spec prune() :: non_neg_integer()
  def prune, do: prune(0, 0)

  defp prune(deleted, batches) when batches >= @prune_max_batches, do: deleted

  defp prune(deleted, batches) do
    %{num_rows: n} =
      Repo.query!(
        """
        DELETE FROM crawler_sightings WHERE ctid = ANY(ARRAY(
          SELECT ctid FROM crawler_sightings WHERE expires_at < (clock_timestamp() AT TIME ZONE 'UTC') LIMIT $1
        ))
        """,
        [@prune_batch]
      )

    if n < @prune_batch, do: deleted + n, else: prune(deleted + n, batches + 1)
  end

  @doc false
  # Test seam: date `engine`'s sighting of `key` (in network `network_key`,
  # or `nil`) at `first_seen_ms` (wall clock), lapsing `ttl_ms` from now (a
  # negative one: already lapsed), replacing any sighting there is. Setting
  # `network_hash` lets a test age a network's earliest live row (#3504).
  @spec put(String.t(), String.t() | nil, atom(), integer(), integer()) :: :ok
  def put(key, network_key, engine, first_seen_ms, ttl_ms) do
    Repo.query!(
      """
      INSERT INTO crawler_sightings AS s (key_hash, network_hash, engine, first_seen_at, expires_at)
      VALUES ($1::bytea, $5::bytea, $2::text,
              'epoch'::timestamp + $3::bigint * interval '1 millisecond',
              (clock_timestamp() AT TIME ZONE 'UTC') + $4::bigint * interval '1 millisecond')
      ON CONFLICT (key_hash, engine) DO UPDATE SET
        network_hash = EXCLUDED.network_hash,
        first_seen_at = EXCLUDED.first_seen_at, expires_at = EXCLUDED.expires_at
      """,
      [key_hash(key), Atom.to_string(engine), first_seen_ms, ttl_ms, network_hash(network_key)]
    )

    :ok
  end

  @doc false
  # Test seam: `{first_seen_ms, ms_until_it_lapses}` for `engine`'s sighting
  # of `key`, or nil.
  @spec fetch(String.t(), atom()) :: {integer(), integer()} | nil
  def fetch(key, engine) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT floor(extract(epoch FROM first_seen_at) * 1000)::bigint,
               ceil(extract(epoch FROM expires_at - (clock_timestamp() AT TIME ZONE 'UTC')) * 1000)::bigint
        FROM crawler_sightings WHERE key_hash = $1 AND engine = $2
        """,
        [key_hash(key), Atom.to_string(engine)]
      )

    case rows do
      [[first_seen_ms, ttl_ms]] -> {first_seen_ms, ttl_ms}
      [] -> nil
    end
  end

  @doc false
  # Test seam: forget every engine's sighting of `key`. A no-op when the
  # database cannot answer (an `on_exit` callback has no sandbox owner).
  @spec forget(String.t()) :: :ok
  def forget(key) do
    shared(fn ->
      Repo.query!("DELETE FROM crawler_sightings WHERE key_hash = $1", [key_hash(key)],
        timeout: @timeout
      )
    end)

    :ok
  end

  @doc false
  # The digest a client key is stored under: the same HMAC as the throttle
  # counters' (`KilnCMS.Keys.ClientDigest`), never a plain hash a dump could
  # reverse. Exported for the tests that assert no address reaches the table
  # in the clear.
  @spec key_hash(String.t()) :: <<_::256>>
  def key_hash(key), do: ClientDigest.digest(key)

  # The exceptions that mean "the store cannot answer", as `ThrottleStore`'s:
  # no connection, no sandbox owner (tests), or Postgres refusing the
  # statement, which includes the table not existing yet.
  defp shared(fun) do
    {:ok, fun.()}
  rescue
    error in [DBConnection.ConnectionError, DBConnection.OwnershipError, Postgrex.Error] ->
      {:unavailable, error}
  end
end
