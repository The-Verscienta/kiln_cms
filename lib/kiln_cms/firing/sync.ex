defmodule KilnCMS.Firing.Sync do
  @moduledoc """
  The **sync API** behind `GET /api/sync`: a full snapshot of a site's public
  content, then only what changed since — upserts *and* deletions — so a
  static-site build, search index or edge cache can mirror Kiln without
  re-reading everything or missing what was taken down.

  `filter[updated_at][gt]` on JSON:API was the nearest substitute, and it cannot
  see a document leave: an unpublished, archived, deleted, locked or
  members-only document simply stops matching, which a poller cannot tell apart
  from "unchanged". The benchmark is Contentful's Sync API (`initial=true` →
  `nextSyncUrl` → deltas that include `DeletedEntry`).

  ## Who it serves

  **Anonymous visibility, always** — whoever calls. An upsert is a document an
  anonymous reader could fetch from `GET /api/content/:type/:slug` right now:
  published, `audience == :public`, not passphrase-locked (#496), not archived,
  and of a live content type. It is read through the resource's own policies
  with no actor (`authorize?: true`), the path the sitemap, feeds and search
  take, *and* filtered explicitly on the same rule, so neither a policy change
  nor a filter change alone can widen it. A document that stops qualifying —
  unpublished, archived, soft-deleted, purged, moved to a members audience,
  locked — is a **tombstone**: its id and type, and nothing else. Never a body,
  a slug or a reason.

  ## Where changes come from

  The PaperTrail version tables. Every editorial write to a document leaves a
  version row, so "which documents changed between two instants" is a range
  read over `version_inserted_at` (indexed per org — see
  `KilnCMS.CMS.VersionPolicies`). Each changed document is then classified by
  its **current** state, not by what the version says: a delta is "what to do
  to your copy now", and the current row is the authority on that.

  Hard purges are covered because version rows outlive the source row
  (`reference_source?(false)`), and a purge is itself a version.

  And the fired artifacts (#2584): a document whose `:json` artifact was
  fired in the window is reported too, though no version was written. A
  re-fire changes the body a mirror holds without an edit: the upgrade sweep
  (`mix kiln.refire_all`), a fragment it embeds or its type's custom fields
  or SEO pattern changing, a lazy format migration. It is classified by
  current state like any changed document, so this source can add an upsert
  of a public document, or a tombstone of one disclosed before, and nothing
  else. See ADR 0114.

  ## What a tombstone may name

  Only an id the sync API has already handed out, recorded in
  `KilnCMS.Firing.SyncExposure` when it was served. The version history alone
  would name every draft an editor touched and every document locked from its
  first save — and it cannot tell which were ever public, because the lock is
  deliberately absent from version rows. See the resource's moduledoc.

  ## Consistency

  Positions are opaque to this module's callers (the controller signs them). A
  delta covers the half-open window `(since, until]`, with `until` fixed on the
  delta's first page, so every page of one delta reads the same window, keyset
  by `{storage resource, id}`. The last page hands back a position whose
  `since` is that `until`.

  `until` trails the clock by a **commit lag** (default 10s, config
  `config :kiln_cms, KilnCMS.Firing.Sync, commit_lag_seconds: n`). A version's
  timestamp is taken when it is inserted, not when its transaction commits, so
  a window that ended at "now" could close over a write still in flight and
  never see it. An artifact's `fired_at` is taken the same way, just before
  its upsert commits (or before an enclosing transaction does), and the same
  lag covers it. The same lag is taken off the initial snapshot's start, so a
  write in flight while the snapshot was read is reported by the first delta.
  Both can report a document twice — every item is idempotent (an upsert
  replaces, a tombstone of something absent is a no-op), and a client applies
  them in order.

  ## A document whose artifact is not ready

  An upsert carries the document's stored artifact, whatever version it was
  fired from: a document whose new fire is still queued (published edits
  waiting their turn, a re-fire) keeps serving its last good artifact until
  that fire lands, as delivery does. Only a document with
  **no** stored artifact at all (published a moment ago, republished after an
  unpublish purged it, or never fired) cannot be served.

  Such a document is **pending**, not a reason to refuse the page. A fire is
  queued for it (`FireWorker.enqueue_backfill/1`, #1621), it is left out of
  `items`, and the page answers with it in `pending`. The position moves on,
  and the pending document travels with it (the controller signs both into
  the cursor): every later page re-checks what it carries first and serves each one, as an ordinary upsert,
  once its artifact exists — or as a tombstone if it stopped being public. So
  one slow fire cannot stall a mirror, and a client that never looks at
  `pending` still receives the document, one poll later than the rest.

  A cursor carries at most `max_pending` documents (default 25, config `config :kiln_cms, KilnCMS.Firing.Sync, max_pending: n`),
  because it travels in a signed cursor on a URL. A page that would carry more
  is refused whole as `:backfilling`, as every page with a miss was before:
  fires are queued for all of its misses and the same request succeeds once
  enough of them have run.

  ## What it does not see

  A change that neither writes a version nor fires the document. Since
  #2584 re-fires are seen (above); what is left is delivery that is not in
  the artifact at all, such as a CDN purge or a cache setting.

  A re-fire reports the document with the `updated_at` it had: the edit time
  does not move, only the body. A re-fire that produced the same body is
  reported too; an upsert is idempotent.
  """

  require Ash.Query

  alias KilnCMS.CMS.Audiences
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.LatestEdit
  alias KilnCMS.Firing
  alias KilnCMS.Firing.Cache
  alias KilnCMS.Firing.Delivery
  alias KilnCMS.Firing.Engine
  alias KilnCMS.Firing.FireWorker
  alias KilnCMS.SystemActor

  @default_commit_lag_seconds 10
  @default_max_pending 25

  # The fields an upsert needs, and nothing else — above all not `blocks`: the
  # body a caller gets is the fired artifact, never the editable tree.
  @record_fields [
    :id,
    :org_id,
    :slug,
    :locale,
    :state,
    :audience,
    :access_password_hash,
    :published_at,
    :updated_at
  ]

  @typedoc "Keyset resume point: a storage resource's module name and the last id."
  @type after_key :: {String.t(), Ash.UUID.t()} | nil

  @typedoc """
  Where a sync stands.

    * `{:initial, started_at, after}` — paging the snapshot that began at
      `started_at`.
    * `{:delta, since, until, after}` — paging the changes in `(since, until]`;
      `until` is `nil` until the delta's first page fixes it.
  """
  @type position ::
          {:initial, DateTime.t(), after_key()}
          | {:delta, DateTime.t(), DateTime.t() | nil, after_key()}

  @typedoc """
  An upsert or a tombstone. An upsert's `artifact` is the fired body, either
  as a map or, when it came from the cache, as a `Jason.Fragment` holding its
  JSON. Both encode to the same bytes.
  """
  @type item :: map()

  @typedoc """
  A document a page could not serve yet: the key a position carries it by
  (`{storage resource name, id}`) and what the response says about it.
  """
  @type pending :: {{String.t(), Ash.UUID.t()}, map()}

  @type result ::
          {:ok, [item()], position(), boolean(), [pending()]}
          | {:error, :unknown_type}
          | :backfilling
          | :unavailable

  @doc "The position a new sync starts from."
  @spec start(DateTime.t()) :: position()
  def start(now \\ DateTime.utc_now()), do: {:initial, now, nil}

  @doc """
  One page of a sync.

  Returns `{:ok, items, next_position, has_more?, pending}`. With `has_more?`
  true the caller should ask again straight away; with it false,
  `next_position` is the one to store and poll from later. `pending` is what
  the next request must pass back as the `:pending` option, with
  `next_position` (see "A document whose artifact is not ready").

  `type` scopes the sync to one content type (compiled or dynamic) or, when
  `nil`, covers every type the org has. It must stay the same for every page
  and delta of one sync — the positions assume it.

  A document on the page with no stored artifact yet is queued for firing and
  returned in `pending` instead of `items`. `:backfilling` means the page has
  more such documents than the position may carry: a firing job is queued for
  **every** one of them, and the same position (with the same `:pending`)
  succeeds on a retry once they have run. `:unavailable` is a database outage.

  Options: `:limit` (items per page), `:surface` (the artifact surface to
  embed, default `:json`), `:bodies` (default `true`), `:pending` (the keys
  the previous page returned in `pending`, default `[]`), `:max_pending`,
  `:now`, `:commit_lag` (seconds) and `:refires` (default `true`; `false`
  leaves out documents that were only re-fired, see "Where changes come
  from").

  `bodies: false` answers upserts without `artifact`, `latest_edit_severity`
  and `latest_edit_at`: no artifact is read and none is queued, so the page is
  never `:backfilling`. Exposures are recorded as for any page. The change
  feed's resume (`GET /api/feed`, `KilnCMSWeb.FeedStream`) reads this way: it
  sends identifiers and nothing else.
  """
  @spec page(Ash.UUID.t(), String.t() | nil, position(), keyword()) :: result()
  def page(org_id, type, position, opts \\ []) do
    with {:ok, scopes} <- scopes(org_id, type) do
      ctx = %{
        org_id: org_id,
        limit: Keyword.get(opts, :limit, 100),
        surface: Keyword.get(opts, :surface, :json),
        bodies?: Keyword.get(opts, :bodies, true),
        live_definitions: live_definitions(org_id),
        now: Keyword.get(opts, :now) || DateTime.utc_now(),
        lag: Keyword.get(opts, :commit_lag) || commit_lag_seconds(),
        refires?: Keyword.get(opts, :refires, true),
        room: 0
      }

      cap = Keyword.get(opts, :max_pending) || max_pending()
      carried = Keyword.get(opts, :pending, [])

      # What earlier pages could not serve comes first, then the page itself
      # with whatever room in the position is left.
      with {:ok, settled, still} <-
             settle(scopes, carried, %{ctx | room: max(cap, length(carried))}),
           {:ok, items, next, more?, fresh} <-
             run(scopes, position, %{ctx | room: cap - length(still)}) do
        # A carried document whose fire has now landed is in the window too
        # (#2584): served once, as the settled item.
        settled_ids = MapSet.new(settled, & &1.id)
        items = Enum.reject(items, &MapSet.member?(settled_ids, &1.id))

        {:ok, settled ++ items, next, more?, Enum.uniq_by(still ++ fresh, &elem(&1, 0))}
      end
    end
  rescue
    e ->
      if Delivery.db_unavailable?(e), do: :unavailable, else: reraise(e, __STACKTRACE__)
  end

  @doc """
  The commit lag, in seconds: how far a delta's `until` trails the clock
  (config `config :kiln_cms, KilnCMS.Firing.Sync, commit_lag_seconds: n`,
  default 10). See "Consistency".
  """
  @spec commit_lag_seconds() :: non_neg_integer()
  def commit_lag_seconds do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:commit_lag_seconds, @default_commit_lag_seconds)
  end

  @doc """
  How many pending documents a position may carry (config
  `config :kiln_cms, KilnCMS.Firing.Sync, max_pending: n`, default 25). See
  "A document whose artifact is not ready".
  """
  @spec max_pending() :: non_neg_integer()
  def max_pending do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:max_pending, @default_max_pending)
  end

  # ── Pending documents from earlier pages ─────────────────────────────────

  # Each carried document classified by its current state, exactly as a delta
  # classifies a changed one: an upsert once its artifact exists, a tombstone
  # if it stopped being public (its id was disclosed by the page that marked
  # it pending), still pending otherwise. A key naming a storage resource
  # outside this sync's scopes (a type removed since) is dropped.
  defp settle(_scopes, [], _ctx), do: {:ok, [], []}

  defp settle(scopes, carried, ctx) do
    by_name = Map.new(scopes, &{&1.name, &1})

    carried
    |> Enum.flat_map(fn {name, id} ->
      case by_name do
        %{^name => scope} -> [{scope, id}]
        _gone -> []
      end
    end)
    |> Enum.uniq_by(fn {scope, id} -> {scope.name, id} end)
    |> Enum.sort_by(fn {scope, id} -> {scope.name, id} end)
    |> classify(ctx)
  end

  # ── Initial snapshot ─────────────────────────────────────────────────────

  defp run(scopes, {:initial, started_at, after_key}, ctx) do
    {records, next_after, more?} =
      collect(scopes, after_key, ctx.limit, fn scope, after_id, n ->
        visible(scope, ctx, after_id: after_id, limit: n)
      end)

    with {:ok, items, pending} <- upserts(records, ctx) do
      record_exposures(records, ctx)

      next =
        if more?,
          do: {:initial, started_at, next_after},
          else: {:delta, lagged(started_at, ctx.lag), nil, nil}

      {:ok, items, next, more?, pending}
    end
  end

  # ── Delta ────────────────────────────────────────────────────────────────

  defp run(scopes, {:delta, since, nil, after_key}, ctx) do
    until = lagged(ctx.now, ctx.lag)

    # Nothing can be settled yet: the window would end before it starts.
    if DateTime.compare(until, since) == :gt do
      run(scopes, {:delta, since, until, after_key}, ctx)
    else
      {:ok, [], {:delta, since, nil, nil}, false, []}
    end
  end

  defp run(scopes, {:delta, since, until, after_key}, ctx) do
    {ids_by_scope, next_after, more?} =
      collect(scopes, after_key, ctx.limit, fn scope, after_id, n ->
        scope
        |> changed_ids(ctx, since, until, after_id, n)
        |> Enum.map(&{scope, &1})
      end)

    with {:ok, items, pending} <- classify(ids_by_scope, ctx) do
      next =
        if more?,
          do: {:delta, since, until, next_after},
          else: {:delta, until, nil, nil}

      {:ok, items, next, more?, pending}
    end
  end

  defp lagged(at, lag), do: DateTime.add(at, -lag, :second)

  # Walk the scopes in keyset order from `after_key`, taking up to `limit`
  # rows. `fetch` returns rows for one scope, each either a record or a
  # `{scope, id}` pair — whatever it returns, its id is the keyset.
  #
  # "More" is claimed when a scope filled the page: a following page may then
  # come back empty, which costs a request, where the alternative (probing
  # every later scope for a row) costs a query per type on every page.
  defp collect(scopes, after_key, limit, fetch) do
    scopes
    |> resume_from(after_key)
    |> Enum.reduce_while({[], nil, false}, fn {scope, after_id}, {acc, last, _more?} ->
      remaining = limit - length(acc)
      rows = fetch.(scope, after_id, remaining)
      acc = acc ++ rows
      last = if rows == [], do: last, else: {scope.name, row_id(List.last(rows))}

      if length(rows) >= remaining,
        do: {:halt, {acc, last, true}},
        else: {:cont, {acc, last, false}}
    end)
  end

  defp row_id({_scope, id}), do: id
  defp row_id(%{id: id}), do: id

  # The scopes at or after `after_key`, each with the id to resume after.
  # Keyed by the resource's NAME, not its index in the list: a deploy that adds
  # a content type between two pages would shift every index after it.
  defp resume_from(scopes, nil), do: Enum.map(scopes, &{&1, nil})

  defp resume_from(scopes, {name, id}) do
    scopes
    |> Enum.drop_while(&(&1.name < name))
    |> Enum.map(fn
      %{name: ^name} = scope -> {scope, id}
      scope -> {scope, nil}
    end)
  end

  # ── Scopes: where each type's documents are stored ───────────────────────

  # One scope per storage table, in name order. A dynamic type shares the
  # entry tier (D17), so scoping to one narrows that table by definition.
  defp scopes(_org_id, nil) do
    compiled =
      ContentTypes.all()
      |> Enum.map(& &1.resource)
      |> Enum.uniq()
      |> Enum.map(&scope(&1, nil))

    {:ok, Enum.sort_by([scope(KilnCMS.CMS.Entry, nil) | compiled], & &1.name)}
  end

  defp scopes(org_id, type) do
    case ContentTypes.get(type, org_id) do
      %{source: :dynamic, definition: %{id: id}} -> {:ok, [scope(KilnCMS.CMS.Entry, id)]}
      %{resource: resource} when not is_nil(resource) -> {:ok, [scope(resource, nil)]}
      _ -> {:error, :unknown_type}
    end
  end

  defp scope(resource, definition_id),
    do: %{resource: resource, name: inspect(resource), definition_id: definition_id}

  # The org's dynamic types that delivery still serves — `ContentTypes.get/2`
  # is the gate `GET /api/content/:type/:slug` resolves through, and it does
  # not find an archived type. Their documents are not "visible" either.
  defp live_definitions(org_id) do
    org_id
    |> ContentTypes.dynamic_all()
    |> Map.new(&{&1.definition.id, to_string(&1.type)})
  end

  # ── Visibility ───────────────────────────────────────────────────────────

  # Documents an anonymous reader may read right now, keyset by id.
  #
  # Read through the resource's own policies with no actor — the rule that
  # keeps drafts, gated audiences and locked documents out of the sitemap,
  # feeds and search — AND filtered on the same rule explicitly, the way
  # `Audiences.public_to_anonymous?/1` states it. Either alone would do today;
  # both means a later edit to one cannot quietly widen what sync discloses.
  # Archived rows are excluded by AshArchival's base filter.
  defp visible(scope, ctx, opts) do
    query =
      scope.resource
      |> Ash.Query.for_read(:read, %{}, actor: nil, tenant: ctx.org_id, authorize?: true)
      |> Ash.Query.filter(
        state == :published and audience == :public and is_nil(access_password_hash)
      )
      |> Ash.Query.select(select_fields(scope))
      |> Ash.Query.sort(id: :asc)
      |> scope_to_definitions(scope, ctx)

    query =
      case opts do
        [ids: ids] ->
          Ash.Query.filter(query, id in ^ids)

        [after_id: after_id, limit: limit] ->
          query
          |> then(&if after_id, do: Ash.Query.filter(&1, id > ^after_id), else: &1)
          |> Ash.Query.limit(limit)
      end

    query
    |> Ash.read!()
    # Belt and braces for the belt and braces: nothing reaches a response
    # without passing the stated rule in Elixir too.
    |> Enum.filter(&Audiences.public_to_anonymous?/1)
  end

  defp select_fields(%{resource: KilnCMS.CMS.Entry}), do: [:type_definition_id | @record_fields]
  defp select_fields(_scope), do: @record_fields

  # A dynamic-type scope reads its own definition; the all-types entry scope
  # reads every LIVE definition — an archived type's documents are not served.
  defp scope_to_definitions(query, %{resource: KilnCMS.CMS.Entry, definition_id: nil}, ctx) do
    ids = Map.keys(ctx.live_definitions)
    Ash.Query.filter(query, type_definition_id in ^ids)
  end

  defp scope_to_definitions(query, %{definition_id: nil}, _ctx), do: query

  defp scope_to_definitions(query, %{definition_id: id}, _ctx),
    do: Ash.Query.filter(query, type_definition_id == ^id)

  # ── Changed documents ────────────────────────────────────────────────────

  # Every document with a version — or, unless `refires: false`, a fire — in
  # `(since, until]`, keyset by id.
  #
  # Raw SQL for the shape Ash can't express: DISTINCT over version rows, read
  # through the `(org_id, version_inserted_at)` index. Version rows are never
  # returned — only the source ids — and each id is re-read through the
  # visibility rule above before anything about it reaches a response.
  #
  # The second source is the document's `:json` artifact (#2584): a re-fire
  # (an upgrade sweep, a fragment or custom-field change, an SEO pattern, a
  # lazy format migration) rewrites the body and writes no version. Every fire
  # writes all surfaces with one `fired_at` (`Engine.persist/4`), so the
  # `:json` row stands for the fire whatever surface the sync embeds. It only
  # ever ADDS ids: each is classified by current state like a versioned one,
  # so a re-fired draft or members-only document is dropped unless the sync
  # API disclosed it before. A purge deletes the artifacts, so this source
  # never names a purged document; the version of the purge does. Read
  # through `published_artifacts_org_json_fired_at_index`, which covers the
  # filter and returns the id from the index; for a window holding most of
  # the corpus Postgres may walk the identity index in id order instead, and
  # stop at the limit (`KilnCMS.Firing.SyncRefireIndexTest`).
  #
  # Each branch takes its own `limit` in id order before the union, so a
  # window holding a whole re-fired corpus is cut down in each branch rather
  # than merged whole.
  #
  # A dynamic-type scope narrows by the source row's definition, or — for a
  # purged row, which has none — by the one the sync API recorded when it
  # disclosed the document. A purged document it never disclosed gets no
  # tombstone anyway.
  # Module.concat on a module Kiln already defines (a registered resource or its AshPaperTrail
  # Version twin): no new atom from input.
  # sobelow_skip ["SQL.Query", "DOS.ModuleConcat"]
  defp changed_ids(scope, ctx, since, until, after_id, limit) do
    version_table = AshPostgres.DataLayer.Info.table(Module.concat(scope.resource, Version))
    source_table = AshPostgres.DataLayer.Info.table(scope.resource)

    params = [
      dump_uuid(ctx.org_id),
      DateTime.to_naive(since),
      DateTime.to_naive(until),
      dump_uuid(after_id),
      limit
    ]

    # $6: the dynamic type's definition, when the scope is one.
    {version_scope, artifact_scope, params} =
      case scope.definition_id do
        nil ->
          {"", "", params}

        id ->
          {"""
           AND (
             EXISTS (SELECT 1 FROM #{source_table} s
                     WHERE s.id = v.version_source_id AND s.type_definition_id = $6)
             OR EXISTS (SELECT 1 FROM sync_exposures e
                        WHERE e.org_id = $1 AND e.document_id = v.version_source_id
                          AND e.type_definition_id = $6)
           )
           """,
           """
           AND EXISTS (SELECT 1 FROM #{source_table} s
                       WHERE s.id = a.document_id AND s.type_definition_id = $6)
           """, params ++ [dump_uuid(id)]}
      end

    versions = """
    (SELECT DISTINCT v.version_source_id AS id FROM #{version_table} v
     WHERE v.org_id = $1
       AND v.version_inserted_at > $2
       AND v.version_inserted_at <= $3
       AND ($4::uuid IS NULL OR v.version_source_id > $4)
       #{version_scope}
     ORDER BY 1
     LIMIT $5)
    """

    {sql, params} =
      if ctx.refires? do
        # The scope's storage type (one per resource), as the next parameter.
        type_param = "$#{length(params) + 1}"
        type = to_string(Engine.document_type(%{__struct__: scope.resource}))

        refires = """
        (SELECT a.document_id AS id FROM published_artifacts a
         WHERE a.org_id = $1
           AND a.surface = 'json'
           AND a.document_type = #{type_param}
           AND a.fired_at > $2
           AND a.fired_at <= $3
           AND ($4::uuid IS NULL OR a.document_id > $4)
           #{artifact_scope}
         ORDER BY 1
         LIMIT $5)
        """

        {"SELECT id FROM (#{versions} UNION #{refires}) changed ORDER BY id LIMIT $5",
         params ++ [type]}
      else
        {"SELECT id FROM #{versions} changed ORDER BY id LIMIT $5", params}
      end

    %{rows: rows} = KilnCMS.Repo.query!(sql, params)

    Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)
  end

  defp dump_uuid(nil), do: nil
  defp dump_uuid(id), do: Ecto.UUID.dump!(id)

  # Current state decides: visible now → upsert; otherwise a tombstone, if and
  # only if the sync API disclosed it before.
  #
  # Two passes: first what each scope's ids are, then every upsert's artifact
  # for the whole page at once — so a page spanning several types queues every
  # missing artifact in one go (#1621), not those of the first type only.
  defp classify(ids_by_scope, ctx) do
    chunks =
      ids_by_scope
      |> Enum.chunk_by(fn {scope, _id} -> scope.name end)
      |> Enum.map(fn [{scope, _} | _] = chunk ->
        classify_scope(scope, Enum.map(chunk, fn {_scope, id} -> id end), ctx)
      end)

    records = Enum.flat_map(chunks, & &1.records)

    with {:ok, upserts, pending} <- upserts(records, ctx) do
      # Pending documents too: their ids are disclosed in `pending`, so a
      # later tombstone may name them.
      record_exposures(records, ctx)
      upserts_by_id = Map.new(upserts, &{&1.id, &1})

      # Back in id order, so a page reads the way the keyset walked it. A
      # pending document is visible, so it has no exposure here and drops out.
      items =
        Enum.flat_map(chunks, fn %{ids: ids, exposures: exposures} ->
          Enum.flat_map(ids, fn id ->
            cond do
              item = upserts_by_id[id] -> [item]
              exposure = exposures[id] -> [tombstone(exposure)]
              true -> []
            end
          end)
        end)

      {:ok, items, pending}
    end
  end

  defp classify_scope(scope, ids, ctx) do
    records = visible(scope, ctx, ids: ids)
    by_id = Map.new(records, &{&1.id, &1})
    hidden = Enum.reject(ids, &Map.has_key?(by_id, &1))

    exposures =
      if hidden == [],
        do: %{},
        else:
          hidden
          |> Firing.sync_exposures_for!(actor: SystemActor.new(:sync), tenant: ctx.org_id)
          |> Map.new(&{&1.document_id, &1})

    %{ids: ids, records: records, exposures: exposures}
  end

  # ── Items ────────────────────────────────────────────────────────────────

  # Every record's artifact as an upsert, and every record without one as
  # pending — with a fire queued for EVERY missing one on the page at once
  # (#1621), so a page of k never-fired documents costs one round trip, not k.
  #
  # A miss is never simply left out: serving the hits and dropping the misses
  # would hand back a cursor past documents the client never received, and
  # nothing would send them again until they next changed — a hole in the
  # mirror no later delta repairs. The position carries the misses instead
  # (`settle/3`), which keeps the mirror whole without holding the whole page
  # back for one slow fire. Only a page with more misses than the position has
  # room for is refused whole (`:backfilling`): the cursor does not move, and a
  # retry after the fires land serves it.
  #
  # An outage answers `:unavailable` for the page: there is no queue to write
  # to either.
  defp upserts(records, %{bodies?: false} = ctx),
    do: {:ok, Enum.map(records, &identity(&1, ctx)), []}

  defp upserts(records, ctx) do
    case artifacts(records, ctx) do
      :unavailable ->
        :unavailable

      bodies ->
        {served, misses} = Enum.split_with(records, &Map.has_key?(bodies, &1.id))

        misses
        |> Enum.map(&{&1.org_id, Engine.document_type(&1), &1.id})
        |> FireWorker.enqueue_backfill()

        if length(misses) > ctx.room do
          :backfilling
        else
          edits = LatestEdit.for_records(served)

          {:ok,
           Enum.map(served, &upsert(&1, Map.fetch!(bodies, &1.id), Map.get(edits, &1.id), ctx)),
           Enum.map(misses, &pending(&1, ctx))}
        end
    end
  end

  # The page's artifact bodies by document id, cache first, as delivery reads
  # them. A published document with no artifact yet is absent, so `upserts/2`
  # queues it for firing with the rest of the page's misses and marks it
  # pending — the alternative, an upsert without a body, is a copy the client
  # can't use and won't be told about again until the document next changes.
  #
  # Two things keep a page cheap (#1713). A cached body comes back already
  # encoded (`Cache.get_json/4`) and goes into the response as a
  # `Jason.Fragment`: the same bytes encoding the body would give, without
  # walking up to 500 artifact trees on every page. And what the cache does
  # not hold is read in one query per content type, not one per document, then
  # cached like delivery's own reads.
  defp artifacts(records, ctx) do
    {cached, uncached} = Enum.reduce(records, {%{}, []}, &cached_artifact(&1, &2, ctx))

    uncached
    |> Enum.group_by(&Engine.document_type/1, & &1.id)
    |> Enum.reduce_while(cached, fn {type, ids}, bodies ->
      case stored_artifacts(ctx.org_id, type, ids, ctx.surface) do
        {:ok, stored} -> {:cont, Map.merge(bodies, stored)}
        :unavailable -> {:halt, :unavailable}
      end
    end)
  end

  defp cached_artifact(record, {bodies, uncached}, ctx) do
    type = Engine.document_type(record)

    with :miss <- Cache.get_json(record.org_id, type, record.id, ctx.surface),
         :miss <- Cache.get(record.org_id, type, record.id, ctx.surface) do
      {bodies, [record | uncached]}
    else
      {:ok, json} when is_binary(json) ->
        {Map.put(bodies, record.id, Jason.Fragment.new(json)), uncached}

      {:ok, body} ->
        {Map.put(bodies, record.id, body), uncached}
    end
  end

  # `Delivery.read_artifact/4`'s database half, for many documents of one
  # type: the same system actor, the same caching, the same re-fire of a stale
  # row, and the same split of "not fired" (absent) from "database down".
  defp stored_artifacts(org_id, type, ids, surface) do
    # Before the read: a re-fire that commits after it keeps that document's
    # body out of the cache (`Cache.fill/6`, #3433).
    began = Cache.begin()

    case Firing.artifacts_for_documents(type, ids, surface,
           actor: SystemActor.new(:delivery),
           tenant: org_id
         ) do
      {:ok, artifacts} ->
        {:ok,
         Map.new(artifacts, fn %{document_id: id, body: body} = artifact ->
           # `fill/6` has just encoded the body; serve that rather than
           # encode it a second time for the response. A fill a re-fire
           # discarded misses here, and the body is served as it was read.
           Cache.fill(org_id, type, id, surface, body, began)
           Engine.migrate_if_stale(org_id, type, id, artifact)

           case Cache.get_json(org_id, type, id, surface) do
             {:ok, json} -> {id, Jason.Fragment.new(json)}
             :miss -> {id, body}
           end
         end)}

      {:error, error} ->
        if Delivery.db_unavailable?(error), do: :unavailable, else: {:ok, %{}}
    end
  end

  # `latest_edit_severity` / `latest_edit_at` are siblings of the artifact, not
  # part of it (no `format_version` change): how much the document's latest
  # safety edit mattered and when it was made, `nil` when it has none
  # (`KilnCMS.CMS.LatestEdit`; one version query per type for the page).
  defp upsert(record, body, edit, ctx) do
    record
    |> identity(ctx)
    |> Map.merge(%{
      latest_edit_severity: edit && edit.severity,
      latest_edit_at: edit && edit.at,
      artifact: body
    })
  end

  # An upsert without its body (`bodies: false`).
  defp identity(record, ctx) do
    %{
      op: "upsert",
      type: type_name(record, ctx),
      id: record.id,
      slug: record.slug,
      locale: record.locale,
      published_at: record.published_at,
      updated_at: record.updated_at
    }
  end

  # Keyed the way `resume_from/2` names a scope: the storage resource's name.
  # What the response says is only what an upsert would: the document is
  # public, just not fired yet.
  defp pending(record, ctx) do
    {{inspect(record.__struct__), record.id},
     %{type: type_name(record, ctx), id: record.id, slug: record.slug, locale: record.locale}}
  end

  defp tombstone(exposure),
    do: %{op: "delete", type: exposure.type_name, id: exposure.document_id}

  defp type_name(%{type_definition_id: id}, ctx) when is_binary(id),
    do: Map.fetch!(ctx.live_definitions, id)

  defp type_name(record, _ctx), do: to_string(Engine.document_type(record))

  # Remember what was disclosed, so a later tombstone may name it. Inside the
  # page's own request: a page that answered without recording would let the
  # document vanish without a tombstone.
  #
  # Only what is not recorded already, or recorded under another type name (a
  # renamed dynamic type), is written. A mirror re-reads the same pages, and
  # an upsert of rows that are already there still takes their row locks:
  # concurrent requests for one page queued behind each other on them while
  # each held a pool connection (#1713). A read of the page's ids by the
  # `(org_id, document_id)` identity takes no lock. Rows are never deleted,
  # so a row found here is still there when the page is answered.
  defp record_exposures([], _ctx), do: :ok

  defp record_exposures(records, ctx) do
    recorded =
      records
      |> Enum.map(& &1.id)
      |> Firing.sync_exposures_for!(actor: SystemActor.new(:sync), tenant: ctx.org_id)
      |> Map.new(&{&1.document_id, &1.type_name})

    records
    |> Enum.map(fn record ->
      %{
        document_type: Engine.document_type(record),
        document_id: record.id,
        type_name: type_name(record, ctx),
        type_definition_id: Map.get(record, :type_definition_id)
      }
    end)
    |> Enum.reject(&(recorded[&1.document_id] == &1.type_name))
    |> write_exposures(ctx)
  end

  defp write_exposures([], _ctx), do: :ok

  defp write_exposures(exposures, ctx) do
    exposures
    |> Firing.record_sync_exposure!(
      actor: SystemActor.new(:sync),
      tenant: ctx.org_id,
      bulk_options: [return_records?: false, return_errors?: true, stop_on_error?: true]
    )

    :ok
  end
end
