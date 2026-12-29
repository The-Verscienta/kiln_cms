defmodule KilnCMS.Firing.Delivery do
  @moduledoc """
  Resilient read path for public artifact delivery — "stays up when the database
  doesn't" (#341).

  Kiln's delivery reads two things: the **published record** for a slug (to get
  the id + last-modified), and the **fired artifact body** for a surface. Both
  are served from in-BEAM caches (`KilnCMS.Cache` for the record,
  `KilnCMS.Firing.Cache` for the body) — Cachex/ETS, no database. This module
  makes that an *explicit, tested guarantee*:

    * Resolution goes **cache-first** through `KilnCMS.Cache.fetch_published/5`
      (already invalidated precisely on content writes), so a warm slug resolves
      with **zero database queries**.
    * The body read is cache-first (`KilnCMS.Firing.Cache` → artifact table).
    * Every database touch is wrapped: if Postgres is unavailable, a warm request
      is unaffected (it never reaches the DB), and a *cold* request degrades
      gracefully to `:unavailable` (a 503) instead of crashing.

  One database **write** shares the cold path: a row fired before the current
  `@format_version` enqueues a re-fire (#615). It is best-effort and rescued, so
  it cannot turn a served page into an error page, and it never runs on a warm
  request — the guarantee above is unchanged.

  So through a full Postgres outage, delivery keeps answering for any content
  whose record + artifact are warm in cache — a reliability guarantee a
  request-per-query CMS structurally can't match (the BEAM keeps the cache and
  the web layer up independently of the DB connection).

  ## Authorization on this path (#1309, #1402)

  The **record** reads keep `authorize?: false`, deliberately, and the per-site
  comments below point here. Their action's own `filter` is the grant:
  `:public_by_slug` matches published + `:public`-or-unlocked rows and nothing
  else, `:locked_by_slug` matches published + locked rows and returns no block
  tree. Passing an actor instead would change the answer for a signed-in
  reader, and threading the *system actor* would be strictly worse than the
  bypass it replaced: admitting `Checks.SystemActor` on the `Content` read
  policy is a standing grant to every system caller over the whole corpus,
  drafts included, where the bypass is one call site whose filter is pinned by
  tests. A narrower grant is not expressible, so this one stays declared in
  prose.

  The **artifact** read does run as `%KilnCMS.SystemActor{subsystem:
  :delivery}`. By then the audience question is already settled — `resolve/5`
  read the document through that filter — and `PublishedArtifact`'s policy
  admits the actor by name alongside editors and `Checks.DocumentReadable`.
  """
  require Logger

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Firing
  alias KilnCMS.Firing.Cache
  alias KilnCMS.Firing.Engine

  # Exceptions that mean "the query didn't reach a healthy database": a real
  # production outage (`DBConnection.ConnectionError`) or a downed/absent pool
  # (`DBConnection.OwnershipError`, also what the test sandbox raises for an
  # unallowed process). Deliberately NOT `Postgrex.Error` — that is raised for
  # ordinary SQL failures (bad type, undefined column) which are real defects to
  # surface, not transient outages.
  @db_error_modules [DBConnection.ConnectionError, DBConnection.OwnershipError]

  # Ash re-wraps a DB failure in `Ash.Error.Unknown` and stringifies the
  # underlying exception (e.g. "** (DBConnection.ConnectionError) …"), so the
  # struct type is lost by the time it reaches us — match the *full* connection
  # error names (not a bare "ConnectionError", which could appear in an
  # unrelated error message).
  @db_error_signatures ["DBConnection.ConnectionError", "DBConnection.OwnershipError"]

  @doc """
  Resolve the published record for `{type, slug, locale}`, cache-first.

  Returns `{:ok, record}` (DB-free on a cache hit), `:not_found`, or
  `:unavailable` when the database is down and the record isn't cached.

  `unlocks` are passphrase grants (#496) the caller has proved. A request that
  carries any of them skips the cache outright: the cached shape is what an
  anonymous caller may read, and one keyed only on `{org, type, slug, locale}`
  cannot also hold a locked body without eventually serving it to someone who
  proved nothing.

  ## Locale fallback

  `mode` is the request's fallback mode (`KilnCMS.I18n.Fallback`), so the
  record may be in another locale than `locale` — its own `locale` field says
  which, and the caller reports that one.

  Only the site's own chain (`:site`) is cached, under the requested locale's
  key. A narrowed request (`:none`, `{:only, other}`) is answered **from those
  same entries** rather than from keys of its own: it walks its chain and keeps
  the first entry whose record is in the locale it was looked up under. That is
  exact, because the site's chain always tries the requested locale first — a
  `fr-CA` entry holding a French record means no readable `fr-CA` variant
  existed when it was cached, and publishing one busts the entry (`KilnCMS.Cache.bust/3`
  drops every locale key of a slug). So a narrowed request stays DB-free when
  warm, and there is exactly one set of keys to invalidate.
  """
  @spec published(
          Ash.UUID.t(),
          atom() | String.t(),
          String.t(),
          String.t(),
          [String.t()],
          KilnCMS.I18n.Fallback.mode()
        ) ::
          {:ok, struct()} | :not_found | :unavailable
  def published(org_id, type, slug, locale, unlocks \\ [], mode \\ :site) do
    resolve(org_id, type, slug, locale, unlocks, mode)
    |> case do
      nil -> :not_found
      record -> {:ok, record}
    end
  rescue
    e ->
      cond do
        # A DB outage → serve degraded (503) rather than a misleading 404.
        db_unavailable?(e) ->
          :unavailable

        # A missing slug raises `Ash.Error.Invalid` (NotFound) rather than
        # returning nil — the expected not-found path (→ 404), no log noise.
        match?(%Ash.Error.Invalid{}, e) ->
          :not_found

        # Anything else is an unexpected defect in resolution: still answer 404
        # (behavior-preserving) but log it so it isn't silently swallowed.
        true ->
          Logger.warning(
            "Delivery.published unexpected error for #{type}/#{slug}: #{Exception.message(e)}"
          )

          :not_found
      end
  end

  defp resolve(org_id, type, slug, locale, [], :site), do: cached(org_id, type, slug, locale)

  # A narrowed chain, answered from the `:site` entries — see `published/6`.
  defp resolve(org_id, type, slug, locale, [], mode) do
    org_id
    |> KilnCMS.I18n.Fallback.chain(locale, mode)
    |> Enum.find_value(fn step ->
      case cached(org_id, type, slug, step) do
        %{locale: ^step} = record -> record
        _other -> nil
      end
    end)
  end

  defp resolve(org_id, type, slug, locale, unlocks, mode),
    do: read_published(org_id, type, slug, locale, unlocks, mode)

  defp cached(org_id, type, slug, locale) do
    KilnCMS.Cache.fetch_published(org_id, to_string(type), slug, locale, fn ->
      read_published(org_id, type, slug, locale, [], :site)
    end)
  end

  defp read_published(org_id, type, slug, locale, unlocks, mode) do
    # authorize?: false — kept (moduledoc, "Authorization on this path"): the
    # `:public_by_slug` action's own filter carries the published / audience /
    # unlock grant, and a system actor here would be a standing corpus-wide
    # grant rather than this one pinned filter.
    ContentTypes.get_published_by_slug(type, slug, locale,
      unlocks: unlocks,
      fallback: mode,
      authorize?: false,
      tenant: org_id
    )
  end

  @doc """
  Resolve a document that exists, is published, and is passphrase-locked (#496)
  — the lookup behind a `401 password_required`.

  Never cached and never carrying a block tree: the projection is the lock
  read's, so this can describe a document without being able to serve it. The
  caller uses it only to decide between "no such content" and "prove you know
  the passphrase".

  Walks the same fallback chain `published/6` does (`mode`), and answers the
  first locale on it with a locked variant, so the document a `401` names and
  the one `POST …/unlock` verifies against are the same document. It is only
  reached once `published/6` found nothing readable anywhere on the chain.
  """
  @spec locked(
          Ash.UUID.t(),
          atom() | String.t(),
          String.t(),
          String.t(),
          KilnCMS.I18n.Fallback.mode()
        ) :: {:ok, struct()} | :not_found
  def locked(org_id, type, slug, locale, mode \\ :site) do
    org_id
    |> KilnCMS.I18n.Fallback.chain(locale, mode)
    |> Enum.find_value(:not_found, fn step ->
      case locked_in(org_id, type, slug, step) do
        nil -> nil
        record -> {:ok, record}
      end
    end)
  rescue
    _ -> :not_found
  end

  defp locked_in(org_id, type, slug, locale) do
    # authorize?: false — as in `read_published/6`, the action's own filter
    # carries the grant, and it is narrower still: published AND locked,
    # projected without the block tree, so it can describe a document it cannot
    # serve.
    ContentTypes.get_locked_by_slug(type, slug, locale,
      not_found_error?: false,
      authorize?: false,
      tenant: org_id
    )
  end

  @doc """
  Read a fired artifact body, cache-first (`Engine.read/3`).

  Returns `{:ok, body}` (DB-free on a cache hit), `:miss` when the artifact
  hasn't been fired yet, or `:unavailable` when the database is down and the
  body isn't cached.
  """
  @spec read_artifact(Ash.UUID.t(), atom(), Ash.UUID.t(), atom()) ::
          {:ok, map()} | :miss | :unavailable
  def read_artifact(org_id, type, id, surface) do
    # Cache-first, like `Engine.read/4` — but read the artifact table ourselves
    # rather than delegating, because `Engine.read/4` collapses a DB error into
    # the same `:error` it returns for a not-yet-fired artifact. We must tell
    # "not fired" (→ backfill) apart from "database down" (→ serve what's cached,
    # else degrade).
    case Cache.get(org_id, type, id, surface) do
      {:ok, body} -> {:ok, body}
      :miss -> fetch_artifact(org_id, type, id, surface)
    end
  rescue
    e -> if db_unavailable?(e), do: :unavailable, else: reraise(e, __STACKTRACE__)
  end

  defp fetch_artifact(org_id, type, id, surface) do
    # Before the read: a re-fire that commits after it keeps this body out
    # of the cache (`Cache.fill/6`, #3433).
    began = Cache.begin()

    # System actor (#1402) rather than a bypass: `resolve/5` has already
    # authorized the *document* through its action's filter, and
    # `PublishedArtifact`'s read policy admits this actor by name. See the
    # moduledoc.
    case Firing.get_artifact(type, id, surface,
           actor: KilnCMS.SystemActor.new(:delivery),
           tenant: org_id
         ) do
      {:ok, %{body: body} = artifact} ->
        # A row written before the current `@format_version` is served once more
        # and re-fired in the background (#615) — see `Engine.migrate_if_stale/4`.
        # Best-effort by design: this is the delivery path, which must survive an
        # outage that would also make the enqueue fail.
        # Cache before enqueuing — see `Engine.read/4` for why the order matters.
        Cache.fill(org_id, type, id, surface, body, began)
        Engine.migrate_if_stale(org_id, type, id, artifact)
        {:ok, body}

      {:error, error} ->
        if db_unavailable?(error), do: :unavailable, else: :miss

      _ ->
        :miss
    end
  end

  @doc """
  Whether an error means the database is unavailable (vs a genuine bug we must
  not swallow). Handles a raw `DBConnection`/`Postgrex` struct, a membership
  that could not be read (`KilnCMS.Accounts.Scoping.LookupError`), and recurses
  through Ash's wrapping (`%Ash.Error.Unknown{errors: [%{error: "…"}]}`) down to
  the stringified exception message.
  """
  @spec db_unavailable?(term()) :: boolean()
  def db_unavailable?(%mod{}) when mod in @db_error_modules, do: true

  # A membership read that failed, whatever made it fail: the tier it was for is
  # not known, so the answer is "not now", never "not found".
  def db_unavailable?(%KilnCMS.Accounts.Scoping.LookupError{}), do: true

  def db_unavailable?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &db_unavailable?/1)

  def db_unavailable?(%{error: error}), do: db_unavailable?(error)

  def db_unavailable?(message) when is_binary(message),
    do: String.contains?(message, @db_error_signatures)

  def db_unavailable?(_), do: false
end
