defmodule KilnCMS.OrgSettings do
  @moduledoc """
  The one cached, layered read for a per-org settings row (#1080).

  `KilnCMS.Branding`, `KilnCMS.CodeInjection` and `KilnCMS.Feeds` each sit on
  the public delivery hot path and each resolves "this site's row, with the
  operator config underneath" through the same shape: `Cache.fetch` on a
  per-org key, a system read of the one row, a `build/1` that folds the config
  in, and two rules that are easy to get wrong and were written three times:

    * **A `nil` is never cached.** `KilnCMS.Cache.fetch/3` declines to store
      one, so `resolve/2` returns `nil` only for an infrastructure failure —
      which then degrades to the caller's fallback for *one request* rather
      than for the whole TTL. "No row" is not `nil`: it is `build.(nil)`, the
      operator config, and that IS cached (most sites have no row, and caching
      the lookup itself would be a database hit per request forever).
    * **A read that raises degrades, it does not 500.** The table may not
      exist yet mid-rolling-deploy, or the pool may time out under load; every
      page renders through these, so the failure is logged and answered with
      the fallback. A connection checkout that *exits* (the pool or the
      connection's owner went away while the read waited) is the same
      failure and degrades the same way (#3314).

  What that fallback *is* stays the caller's decision, and the point of #1077
  was that it is not always the operator config: `Feeds` degrades to
  summaries-only rather than to a config that might turn full-content on,
  because on the disclosure axis "the operator default" is the wrong
  direction to fail. `resolve/2` therefore takes `:fallback` as a function and
  makes no assumption about it — the shared code is the mechanism, not the
  policy.

  ## Usage

      actor = KilnCMS.OrgSettings.system(:branding)

      KilnCMS.OrgSettings.resolve(org_id,
        cache_key: KilnCMS.Cache.branding_key(org_id),
        ttl: @ttl,
        read:
          &KilnCMS.CMS.list_site_branding(
            tenant: &1,
            actor: actor,
            authorize_with: :error
          ),
        build: &build/1,
        fallback: &defaults/0,
        label: "branding"
      )

  `read` is the code-interface list for the resource, called with the org id;
  it returns `{:ok, rows}` or `{:error, _}` (or raises). `build` receives the
  row or `nil`. `label` names the setting in the degrade log line, and `warn`
  (optional) replaces `Logger.warning/1` for it — a resolver read on every
  request of a surface anyone can reach rate-limits its own line (#2248).

  ## Who the row is read as (#1659)

  The page renders for anonymous visitors, so there is no request actor to read
  the row as. Each resolver reads it as `system/1`, a `KilnCMS.SystemActor`
  that the resource admits for `read` (a `:public` row admits everyone; an
  `:admin` or `:editor` one names the system actor through `OrgSettings`'
  `system_actions:` option).

  Take the actor in the caller, before `resolve/2`, and close over it in
  `read`: a cache miss usually runs `read` on a Cachex courier process, where
  the test seams (`with_actor/2`, and `with_actor/3` for one subsystem; both
  process-local) do not reach. Only a miss from a caller that holds a database
  connection (inside a transaction) runs `read` in the caller, uncached
  (`KilnCMS.Cache.fetch/3`), so a resolver that takes the actor inside `read`
  would pass there and fail everywhere else.

  **With `authorize_with: :error`, always.** A refused read filters to "no
  row", and "no row" is `build.(nil)`, the operator config, which is *cached*
  for the whole TTL. For `Feeds` that is exactly the wider disclosure `:fallback`
  exists to avoid. A refusal that raises is an infrastructure failure instead:
  logged, not cached, and answered with the fallback.
  """

  require Logger

  # See `with_actor/2` and `with_actor/3`.
  @actor_override {__MODULE__, :actor_override}

  @doc """
  The actor a per-org settings resolver reads its row as (#1659): a
  `KilnCMS.SystemActor` labelled with the resolver's `subsystem`.
  """
  @spec system(atom()) :: KilnCMS.SystemActor.t() | nil
  def system(subsystem) when is_atom(subsystem) do
    case Process.get(@actor_override, :unset) do
      :unset ->
        case Process.get(subsystem_override(subsystem), :unset) do
          :unset -> KilnCMS.SystemActor.new(subsystem)
          actor -> actor
        end

      actor ->
        actor
    end
  end

  @doc false
  # Test seam (#1659): run `fun` with `system/1` answering `actor` in this
  # process for EVERY subsystem, so a test can take the grants away and prove
  # each resolver fails CLOSED to its fallback instead of caching the operator
  # config. It wins over `with_actor/3`. Over HTTP it also refuses every other
  # resolver the request reads (the admin allowlist, branding, ...), so a test
  # of one decision there wants `with_actor/3`. Process-local, and nothing on a
  # request path calls it; code that could call it could equally pass any
  # actor it liked.
  @spec with_actor(term(), (-> result)) :: result when result: term()
  def with_actor(actor, fun), do: with_override(@actor_override, actor, fun)

  @doc false
  # Test seam (#2535): `with_actor/2` for one subsystem only, so a test can
  # refuse one resolver's read and leave the rest of the request alone.
  #
  # A key of OrgSettings' own rather than `KilnCMS.SystemActor.with_override/3`:
  # some subsystems (`:security`, `:security_alerts`) name both a settings row
  # and a worker's grant, and their tests take the worker's grant away through
  # that override while the settings read still answers.
  @spec with_actor(atom(), term(), (-> result)) :: result when result: term()
  def with_actor(subsystem, actor, fun) when is_atom(subsystem),
    do: with_override(subsystem_override(subsystem), actor, fun)

  defp subsystem_override(subsystem), do: {__MODULE__, :actor_override, subsystem}

  defp with_override(key, actor, fun) do
    previous = Process.get(key, :unset)
    Process.put(key, actor)

    try do
      fun.()
    after
      if previous == :unset,
        do: Process.delete(key),
        else: Process.put(key, previous)
    end
  end

  @type opts :: [
          cache_key: term(),
          ttl: pos_integer(),
          read: (Ash.UUID.t() -> {:ok, [struct()]} | {:error, term()}),
          build: (struct() | nil -> term()),
          fallback: (-> term()),
          label: String.t(),
          warn: (String.t() -> term())
        ]

  @doc """
  The resolved value for `org_id` — cached under `:cache_key` for `:ttl`, built
  by `:build` from the row (or `nil` when the site has none), or `:fallback`
  (uncached) when the row could not be read.
  """
  @spec resolve(Ash.UUID.t(), opts()) :: term()
  def resolve(org_id, opts) when is_binary(org_id) do
    fallback = Keyword.fetch!(opts, :fallback)

    case fetch(org_id, opts) do
      {:ok, value} -> value
      :error -> fallback.()
    end
  end

  @doc """
  Like `resolve/2`, but says when the row could not be read instead of
  answering the fallback: `{:ok, value}` from the same cache entry, or `:error`
  (nothing cached). For a caller whose answer must not be the degraded one,
  such as a response a shared cache would keep. `:fallback` is not used.
  """
  @spec fetch(Ash.UUID.t(), opts()) :: {:ok, term()} | :error
  def fetch(org_id, opts) when is_binary(org_id) do
    cache_key = Keyword.fetch!(opts, :cache_key)
    ttl = Keyword.fetch!(opts, :ttl)

    # `resolve_uncached/2` returns nil only on an infrastructure failure, which
    # the cache then declines to store — see the moduledoc.
    case KilnCMS.Cache.fetch(cache_key, ttl, fn -> resolve_uncached(org_id, opts) end) do
      nil -> :error
      value -> {:ok, value}
    end
  end

  @doc """
  The uncached half: `build.(row_or_nil)`, or `nil` when the read failed. Public
  so a caller with its own cache shape (a second key, a different TTL) can still
  share the read-and-degrade rule.
  """
  @spec resolve_uncached(Ash.UUID.t(), opts()) :: term() | nil
  def resolve_uncached(org_id, opts) when is_binary(org_id) do
    build = Keyword.fetch!(opts, :build)

    case row(org_id, opts) do
      :error -> nil
      row -> build.(row)
    end
  end

  # A system read, tenant-scoped, as the caller's `read` function spells it
  # (see "Who the row is read as"). Returns the row, `nil` when the site has
  # none, or `:error` on an infrastructure failure or a refusal (which must NOT
  # be cached).
  defp row(org_id, opts) do
    read = Keyword.fetch!(opts, :read)

    case read.(org_id) do
      {:ok, [row | _rest]} -> row
      {:ok, []} -> nil
      {:error, reason} -> degrade(opts, inspect(reason))
      other -> degrade(opts, inspect(other))
    end
  rescue
    error -> degrade(opts, Exception.message(error))
  catch
    # A connection checkout that EXITS rather than raises (#3314): the pool or
    # the connection's owner went away while this read queued for it
    # (`DBConnection.Holder.checkout/3` exits with `{reason, {Holder, :checkout,
    # _}}`). It is the same infrastructure failure as a pool timeout, so it
    # degrades the same way. Left alone, it would crash the request or mount,
    # and on a courier read it would crash every caller waiting on the key.
    # Any other exit is not a failed read and propagates as before. Only the
    # inner reason is logged: the checkout's opts carry the query's
    # `cast_params:`, which must not reach the log.
    :exit, {reason, {DBConnection.Holder, :checkout, _args}} ->
      degrade(opts, Exception.format_exit(reason))
  end

  defp degrade(opts, detail) do
    label = Keyword.get(opts, :label, "settings")
    message = "#{label} lookup failed, serving the fallback for this request: #{detail}"

    case Keyword.get(opts, :warn) do
      nil -> Logger.warning(message)
      warn -> warn.(message)
    end

    :error
  end
end
