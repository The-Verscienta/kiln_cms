defmodule KilnCMS.History do
  @moduledoc """
  The event-log domain + fold engine (Kiln v2 — decision D14).

  `record/5` appends a block-level event; `replay/3` folds events into the block
  tree at a point in time (full history / time-travel); `preview_at/3` renders a
  past state for a read-only time-travel preview; `changes/3` lists a
  document's recent saves (`KilnCMS.History.Changes`), which the content
  editor's History panel shows.

  A save of a document on any content tier (a page, a post, a generated type,
  an entry of an admin-defined type) records what it changed through
  `latest/3` and `record_batch/4` (`KilnCMS.CMS.Changes.RecordBlockEvents`), in
  the save's own transaction, and `purge_document/3` deletes a hard-deleted
  document's events. A `document_type` is a compiled type's atom, or `:entry`
  for every entry.
  `prune/1` deletes what a document's newest snapshot older than
  `retention_days/0` has superseded (`KilnCMS.History.PruneWorker`, daily).
  Blocks are stored and compared in one form,
  `KilnCMS.CMS.TypedBlocks.canonical/1`.

  ## Who the event log is read and written as (#1659)

  Every read and write here runs as `system/0`, a `KilnCMS.SystemActor` that
  `KilnCMS.History.DocumentEvent` admits by action name: `append`,
  `anonymize_actor`, `purge`, `prune`, the per-document `for_document` read,
  the erasure sweep's `by_actor` read and the prune's two, `old_snapshots` and
  `below_seq`. The plain `read` is not admitted, since nothing here lists the
  whole log. See `docs/policy-matrix.md`, "The system
  actor".

  Each call **fails closed** (`authorize_with: :error`, or
  `authorize_query_with: :error` on the erasure sweep). A refused read filters
  to "no events", and here that answer is never harmless: `next_seq/2` would
  hand out sequence number 1 again, `replay/3` would fold an empty document,
  the GDPR erasure sweep would update nothing and report success, and the
  prune would delete nothing and report a log within its retention.
  """
  use Ash.Domain

  require Ash.Query

  resources do
    resource KilnCMS.History.DocumentEvent do
      define :list_events, action: :read
      define :events_for, action: :for_document, args: [:document_type, :document_id]
      define :events_by_actor, action: :by_actor, args: [:actor_id]
      define :append_event, action: :append
      define :purge_event, action: :purge
      define :old_snapshots, action: :old_snapshots, args: [:before]

      define :events_below,
        action: :below_seq,
        args: [:document_type, :document_id, :seq]

      define :prune_event, action: :prune
    end
  end

  alias KilnCMS.Blocks
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.ErrorSummary
  alias KilnCMS.History.Changes
  alias KilnCMS.History.DocumentEvent

  # See `with_actor/2`.
  @actor_override {__MODULE__, :actor_override}

  @doc """
  The actor the History API reads and writes the event log as (#1659).

  A `KilnCMS.SystemActor`, admitted by name on `KilnCMS.History.DocumentEvent`
  (`append`, `anonymize_actor`, `purge`, `prune`, `for_document`, `by_actor`,
  `old_snapshots`, `below_seq`), rather than
  `authorize?: false`, which would skip every policy on it.
  """
  @spec system() :: KilnCMS.SystemActor.t() | nil
  def system do
    case Process.get(@actor_override, :unset) do
      :unset -> KilnCMS.SystemActor.new(:history)
      actor -> actor
    end
  end

  @doc false
  # Test seam (#1659): run `fun` with `system/0` answering `actor` in this
  # process. It exists so a test can take the grant away and prove that every
  # event-log read and write fails CLOSED (raises) rather than filtering to
  # "no events". Process-local, and nothing on a request path calls it; code
  # that could call it could equally pass any actor it liked.
  @spec with_actor(term(), (-> result)) :: result when result: term()
  def with_actor(actor, fun) do
    previous = Process.get(@actor_override, :unset)
    Process.put(@actor_override, actor)

    try do
      fun.()
    after
      if previous == :unset,
        do: Process.delete(@actor_override),
        else: Process.put(@actor_override, previous)
    end
  end

  @doc """
  Null the `actor_id` on every event a now-erased user produced, retaining the
  events themselves (#212/#219). Runs as `system/0`.

  **Fails closed.** A bulk update authorizes its query as a filter by default,
  so a lost grant would match no rows, update nothing and return success: an
  erasure that erased nothing. `authorize_query_with: :error` turns that into a
  raise, which the per-org rescue below records as a failed org, so the caller
  sees the erasure as incomplete and retries it.
  """
  @spec anonymize_actor(Ecto.UUID.t()) :: :ok
  def anonymize_actor(actor_id) when is_binary(actor_id) do
    # An erased user's events may live in several orgs — iterate them
    # explicitly (#419 strict-tenancy prep) instead of one tenant-less global
    # sweep. Each org is isolated: one org's transient failure must not abort
    # erasure for the rest (a partial GDPR erasure is a compliance gap), so a
    # failure is logged and the sweep continues, then re-raised at the end so
    # the caller can retry (the op is idempotent).
    failures =
      Enum.reduce(KilnCMS.Accounts.list_org_ids(), [], fn org_id, failed ->
        try do
          DocumentEvent
          |> Ash.Query.for_read(:by_actor, %{actor_id: actor_id},
            actor: system(),
            tenant: org_id
          )
          |> Ash.bulk_update!(:anonymize_actor, %{},
            actor: system(),
            authorize_query_with: :error,
            authorize_changeset_with: :error,
            tenant: org_id,
            return_records?: false,
            return_errors?: true
          )

          failed
        rescue
          error ->
            require Logger

            Logger.error(
              "anonymize_actor failed for org #{org_id}: #{ErrorSummary.describe(error)}"
            )

            [org_id | failed]
        end
      end)

    unless failures == [] do
      raise "anonymize_actor incomplete for orgs #{inspect(failures)} — retry the erasure"
    end

    :ok
  end

  # Two editors can race next_seq/2; the :doc_seq identity turns the loser into
  # a unique-constraint error, so re-read and retry a bounded number of times.
  @seq_conflict_retries 3

  @doc "Append an event, assigning the next per-document sequence number."
  @spec record(atom(), term(), atom(), map(), keyword()) ::
          {:ok, DocumentEvent.t()} | {:error, term()}
  def record(document_type, document_id, kind, payload, opts \\ []) do
    do_record(document_type, document_id, kind, payload, opts, @seq_conflict_retries)
  end

  defp do_record(document_type, document_id, kind, payload, opts, retries) do
    # Stamp the event with the document's own site when the caller knows it
    # (epic #336). The sequence read runs under the same tenant as the write:
    # the `:doc_seq` identity is per org, and strict tenancy (#419) refuses a
    # tenant-less read outright. Without `:org_id` the fail-open build reads
    # across orgs and the write defaults to the sole org, as before.
    result =
      append_event(
        %{
          document_type: document_type,
          document_id: document_id,
          seq: next_seq(document_type, document_id, opts[:org_id]),
          kind: kind,
          payload: payload,
          actor_id: opts[:actor_id]
        },
        actor: system(),
        tenant: opts[:org_id]
      )

    case result do
      {:error, error} when retries > 0 ->
        if seq_conflict?(error),
          do: do_record(document_type, document_id, kind, payload, opts, retries - 1),
          else: result

      _ ->
        result
    end
  end

  defp seq_conflict?(%Ash.Error.Invalid{errors: errors}) do
    Enum.any?(errors, fn
      %Ash.Error.Changes.InvalidAttribute{field: field} ->
        field in [:seq, :document_id, :document_type]

      %{constraint_name: "document_events_doc_seq_index"} ->
        true

      _ ->
        false
    end)
  end

  defp seq_conflict?(_), do: false

  @doc """
  The newest event of a document: its sequence number and the `"head"` digest
  it carries, `nil` on an event that carries none (one appended by `record/5`).
  `nil` for a document with no events.

  Fails closed, like `next_seq/2`: a refused read would answer "no events" and
  the caller would start the document's sequence over.
  """
  @spec latest(atom(), term(), Ecto.UUID.t() | nil) ::
          %{seq: pos_integer(), head: String.t() | nil} | nil
  def latest(document_type, document_id, org_id) do
    document_type
    |> for_document(document_id, org_id)
    |> Ash.Query.sort([seq: :desc], prepend?: true)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:seq])
    |> Ash.Query.load(:head)
    |> Ash.read_one!(authorize_with: :error)
    |> case do
      nil -> nil
      event -> %{seq: event.seq, head: event.head}
    end
  end

  # Saves the Changes list shows, and the events read to find them. A batch
  # is at most `RecordBlockEvents.snapshot_every/0` events and a baseline, so
  # the second covers the first with room to spare.
  @changes_limit 30
  @changes_event_limit 1_500

  @doc """
  A document's recent saves, newest first, as `KilnCMS.History.Changes` groups
  its events: who saved, when, and how many blocks each save added, removed,
  edited or moved. `replay/3` with a save's `seq` as `:upto_seq` answers the
  blocks as that save left them. `opts` takes `:org_id`, the document's site,
  and `:limit` (default #{@changes_limit}).

  Runs as `system/0`, for any document it is given: **the caller decides who
  may ask**. The content editor asks for the record it has already read as
  the signed-in user, and only when that user may read the record's version
  history, which holds the same bodies.

  No payload is read: a snapshot's is the whole document. Fails closed, like
  every read here.
  """
  @spec changes(atom(), term(), keyword()) :: Changes.t()
  def changes(document_type, document_id, opts \\ []) do
    events =
      document_type
      |> for_document(document_id, opts[:org_id])
      |> Ash.Query.sort([seq: :desc], prepend?: true)
      |> Ash.Query.limit(@changes_event_limit)
      |> Ash.Query.select([:seq, :kind, :actor_id, :inserted_at])
      |> Ash.Query.load(:head)
      |> Ash.read!(authorize_with: :error)

    Changes.list(events,
      limit: Keyword.get(opts, :limit, @changes_limit),
      complete?: length(events) < @changes_event_limit
    )
  end

  @doc """
  Append `events` (`{kind, payload}` pairs) with consecutive sequence numbers
  after `:after_seq`, the `seq` `latest/3` answered (0 for a document with no
  events). `opts` also takes `:org_id` and `:actor_id`, as `record/5` does.

  For a caller that already holds the document's row lock inside a
  transaction, where the numbers cannot be taken by anyone else. There is no
  conflict retry as in `record/5`: a unique violation aborts a Postgres
  transaction, so the second attempt could not run. The first failure stops
  the batch and is returned, for the caller to fail its own write with.
  """
  @spec record_batch(atom(), term(), [{atom(), map()}], keyword()) ::
          {:ok, [DocumentEvent.t()]} | {:error, term()}
  def record_batch(document_type, document_id, events, opts) do
    first = Keyword.fetch!(opts, :after_seq) + 1

    events
    |> Enum.with_index(first)
    |> Enum.reduce_while({:ok, []}, fn {{kind, payload}, seq}, {:ok, appended} ->
      attrs = %{
        document_type: document_type,
        document_id: document_id,
        seq: seq,
        kind: kind,
        payload: payload,
        actor_id: opts[:actor_id]
      }

      case append_event(attrs, actor: system(), tenant: opts[:org_id]) do
        {:ok, event} -> {:cont, {:ok, [event | appended]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, appended} -> {:ok, Enum.reverse(appended)}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Delete every event of a document that is being hard-deleted. `opts` takes
  `:org_id`, the document's site.

  **Fails closed**, like `anonymize_actor/1`: a bulk destroy authorizes its
  query as a filter by default, so a lost grant would match no rows and report
  success, and the purged document's bodies would stay in the log. Both
  halves raise instead, which rolls the purge back.
  """
  @spec purge_document(atom(), term(), keyword()) :: :ok
  def purge_document(document_type, document_id, opts \\ []) do
    document_type
    |> for_document(document_id, opts[:org_id])
    |> Ash.bulk_destroy!(:purge, %{},
      actor: system(),
      authorize_query_with: :error,
      authorize_changeset_with: :error,
      tenant: opts[:org_id],
      return_records?: false,
      return_errors?: true
    )

    :ok
  end

  # Days of history a document keeps behind its newest snapshot when nothing
  # is configured. `KILN_DOCUMENT_EVENT_RETENTION_DAYS` overrides it
  # (`config/runtime/schedules.exs`).
  @default_retention_days 90

  # Events per delete, and snapshot rows per page of the lookup.
  @prune_chunk 500

  @doc """
  How many days of a document's events are kept behind its newest snapshot:
  `KILN_DOCUMENT_EVENT_RETENTION_DAYS`, else #{@default_retention_days}. `0`
  keeps every event forever.
  """
  @spec retention_days() :: non_neg_integer()
  def retention_days,
    do: Application.get_env(:kiln_cms, :document_event_retention_days, @default_retention_days)

  @doc "The retention window when none is configured, in days."
  @spec default_retention_days() :: pos_integer()
  def default_retention_days, do: @default_retention_days

  @doc """
  Delete the events a document no longer needs to replay its recent history.
  Called daily by `KilnCMS.History.PruneWorker`. Runs as `system/0`.

  For each document: find its newest `:snapshot` whose `inserted_at` is older
  than the retention window, and delete that document's events with a lower
  `seq`. That snapshot and everything after it are kept, so:

    * `replay/3` of the current state, and at any point at or after the kept
      snapshot, answers what it did before;
    * a document with no snapshot older than the window loses nothing, however
      old its events are;
    * the newest event always survives, so `latest/3` still answers the true
      head and no sequence number is handed out twice.

  A `replay/3` cut off before the kept snapshot folds what is left, usually
  `[]`.

  Options:

    * `:org_id` - prune one org, or a list of them (default: every org).
    * `:retention_days` - the window, in place of `retention_days/0`. `0`
      keeps forever and deletes nothing.
    * `:older_than` - an explicit `DateTime` cutoff instead.
    * `:chunk_size` - events per delete (default #{@prune_chunk}).

  Org by org, as `anonymize_actor/1` does, and for the same reason: one org's
  failure must not leave the others unpruned. A failed org is logged, the rest
  are still pruned, and the call raises at the end naming them (the prune is
  idempotent, so the next run picks them up). Each delete is its own
  statement of at most `:chunk_size` rows, so a first run over a large
  backlog holds no long transaction.

  **Fails closed.** Every read and delete authorizes as an error, not a
  filter: a lost grant raises rather than finding no old snapshot and
  reporting `{:ok, 0}`.

  Returns `{:ok, deleted_count}`.
  """
  @spec prune(keyword()) :: {:ok, non_neg_integer()}
  def prune(opts \\ []) do
    case prune_cutoff(opts) do
      nil ->
        {:ok, 0}

      cutoff ->
        org_ids =
          if org_id = opts[:org_id], do: List.wrap(org_id), else: KilnCMS.Accounts.list_org_ids()

        chunk = Keyword.get(opts, :chunk_size, @prune_chunk)

        {deleted, failed} =
          Enum.reduce(org_ids, {0, []}, fn org_id, {deleted, failed} ->
            try do
              {deleted + prune_org(org_id, cutoff, chunk), failed}
            rescue
              error ->
                require Logger

                Logger.error(
                  "document event prune failed for org #{org_id}: #{ErrorSummary.describe(error)}"
                )

                {deleted, [org_id | failed]}
            end
          end)

        unless failed == [] do
          raise "document event prune incomplete for orgs #{inspect(Enum.reverse(failed))} " <>
                  "(#{deleted} events deleted elsewhere); the next run retries them"
        end

        {:ok, deleted}
    end
  end

  defp prune_cutoff(opts) do
    case Keyword.fetch(opts, :older_than) do
      {:ok, %DateTime{} = at} ->
        at

      :error ->
        case Keyword.get_lazy(opts, :retention_days, &retention_days/0) do
          days when is_integer(days) and days > 0 ->
            DateTime.add(DateTime.utc_now(), -days * 86_400, :second)

          _keep_forever ->
            nil
        end
    end
  end

  # Two steps, both plain reads the system actor is admitted to by name. One
  # query that joined each event to its document's snapshots would have to
  # read the log from inside an `exists`, which Ash authorizes with the plain
  # `read`, and that one is closed to the system actor: the join would match
  # nothing and the prune would report success.
  defp prune_org(org_id, cutoff, chunk) do
    org_id
    |> newest_old_snapshots(cutoff, chunk)
    |> Enum.reduce(0, fn {{type, id}, seq}, deleted ->
      deleted + prune_below(type, id, seq, org_id, chunk)
    end)
  end

  # `{document_type, document_id} => seq` of each document's newest snapshot
  # older than the cutoff. Read whole before anything is deleted, so the
  # deletes cannot move the pages under the stream; three small columns a row.
  defp newest_old_snapshots(org_id, cutoff, chunk) do
    DocumentEvent
    |> Ash.Query.for_read(:old_snapshots, %{before: cutoff}, actor: system(), tenant: org_id)
    # The type by its stored name, never the atom attribute: one row of a
    # content type the project no longer compiles would fail to load and stop
    # the whole org's prune.
    |> Ash.Query.select([:document_id, :seq])
    |> Ash.Query.load(:document_type_name)
    # In the order of the partial index on snapshots, so each page is a range
    # of it; sorted by id, the planner walks the primary key across every org.
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.stream!(batch_size: chunk, authorize_with: :error)
    |> Enum.reduce(%{}, fn event, newest ->
      Map.update(
        newest,
        {event.document_type_name, event.document_id},
        event.seq,
        &Kernel.max(&1, event.seq)
      )
    end)
  end

  defp prune_below(type, id, seq, org_id, chunk, deleted \\ 0) do
    page =
      events_below!(type, id, seq,
        actor: system(),
        tenant: org_id,
        authorize_with: :error,
        query: [limit: chunk, select: [:id]]
      )

    case page do
      [] ->
        deleted

      page ->
        %Ash.BulkResult{status: :success} =
          prune_event!(page,
            actor: system(),
            tenant: org_id,
            bulk_options: [
              authorize_query_with: :error,
              authorize_changeset_with: :error,
              strategy: [:atomic_batches, :stream],
              batch_size: chunk,
              return_errors?: true
            ]
          )

        prune_below(type, id, seq, org_id, chunk, deleted + length(page))
    end
  end

  @doc """
  The digest of a canonical block list (`KilnCMS.CMS.TypedBlocks.canonical/1`):
  SHA-256 over its JSON with every object's keys sorted, in lowercase hex. The
  `"head"` an event carries.
  """
  @spec digest([map()]) :: String.t()
  def digest(blocks) when is_list(blocks) do
    :sha256
    |> :crypto.hash(Jason.encode_to_iodata!(sorted(blocks)))
    |> Base.encode16(case: :lower)
  end

  defp sorted(%{} = map) do
    map
    |> Enum.map(fn {key, value} -> {to_string(key), sorted(value)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Jason.OrderedObject.new()
  end

  defp sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  defp sorted(other), do: other

  @doc """
  Reconstruct a document's block list by folding its events. `opts`:
  `:upto_seq` (inclusive) or `:upto` (a `DateTime`, inclusive) for time-travel,
  and `:org_id`, the document's site, which strict tenancy requires.

  Time-travel reaches back as far as the log does. `prune/1` deletes a
  document's events below its newest snapshot older than the retention window
  (`retention_days/0`), so a cutoff before that snapshot folds whatever is
  left, usually `[]`, and not the state the document had then. There is no
  error for it: an empty log and a pruned one read the same.
  """
  @spec replay(atom(), term(), keyword()) :: [map()]
  def replay(document_type, document_id, opts \\ []) do
    document_type
    |> events_since_snapshot(document_id, opts)
    |> Enum.reduce([], &fold/2)
  end

  # Fetch only the events the fold can actually use: those at or before the
  # cutoff, starting from the latest snapshot at-or-before it (fold/2 resets
  # its accumulator on a :snapshot, so earlier events never affect the result).
  #
  # Both reads fail closed: a refused snapshot probe would restart the fold at
  # seq 1, and a refused event read would fold to an empty document.
  defp events_since_snapshot(document_type, document_id, opts) do
    base =
      document_type
      |> for_document(document_id, opts[:org_id])
      |> upto_query(opts)

    from_seq =
      base
      |> Ash.Query.filter(kind == :snapshot)
      |> Ash.Query.sort([seq: :desc], prepend?: true)
      |> Ash.Query.limit(1)
      |> Ash.Query.select([:seq])
      |> Ash.read_one!(authorize_with: :error)
      |> case do
        nil -> 1
        snapshot -> snapshot.seq
      end

    base
    |> Ash.Query.filter(seq >= ^from_seq)
    |> Ash.read!(authorize_with: :error)
  end

  # One document's events, oldest first, as `system/0`: the `for_document`
  # read is the only one the system actor is admitted to.
  defp for_document(document_type, document_id, org_id) do
    Ash.Query.for_read(
      DocumentEvent,
      :for_document,
      %{document_type: document_type, document_id: document_id},
      actor: system(),
      tenant: org_id
    )
  end

  defp upto_query(query, opts) do
    cond do
      seq = opts[:upto_seq] -> Ash.Query.filter(query, seq <= ^seq)
      at = opts[:upto] -> Ash.Query.filter(query, inserted_at <= ^at)
      true -> query
    end
  end

  @doc "Render a past state for time-travel preview (reuses the typed serializers)."
  @spec preview_at(atom(), term(), keyword()) :: {:ok, %{blocks: [map()], web: map()}}
  def preview_at(document_type, document_id, opts \\ []) do
    blocks = replay(document_type, document_id, opts)

    html =
      blocks
      |> TypedBlocks.to_typed()
      |> Blocks.Outline.render_web()
      |> IO.iodata_to_binary()

    {:ok, %{blocks: blocks, web: %{"html" => html}}}
  end

  # A uniqueness decision, so it fails CLOSED. A refused read filters to "no
  # events", which would answer 1 for a document that already has a seq 1. The
  # `:doc_seq` identity would still reject the duplicate, but only as a
  # conflict that `do_record/6` retries into the same wrong answer, and a
  # conflict is not what happened. `authorize_with: :error` raises instead.
  defp next_seq(document_type, document_id, org_id) do
    last =
      document_type
      |> for_document(document_id, org_id)
      |> Ash.Query.sort([seq: :desc], prepend?: true)
      |> Ash.Query.limit(1)
      |> Ash.Query.select([:seq])
      |> Ash.read_one!(authorize_with: :error)

    case last do
      nil -> 1
      event -> event.seq + 1
    end
  end

  # ── fold: events → block list ──────────────────────────────────────────────
  # Each clause matches the keys it folds and ignores the rest of the payload:
  # a recorded batch's last event also carries `"head"` (`digest/1`).

  defp fold(%{kind: :snapshot, payload: %{"blocks" => blocks}}, _acc), do: blocks

  defp fold(%{kind: :block_added, payload: %{"block" => block} = p}, acc),
    do: List.insert_at(acc, p["index"] || length(acc), block)

  defp fold(%{kind: :block_removed, payload: %{"block_id" => id}}, acc),
    do: Enum.reject(acc, &(block_id(&1) == id))

  defp fold(%{kind: :block_updated, payload: %{"block_id" => id, "block" => block}}, acc),
    do: Enum.map(acc, fn b -> if block_id(b) == id, do: block, else: b end)

  defp fold(%{kind: :blocks_reordered, payload: %{"order" => order}}, acc),
    do:
      Enum.sort_by(acc, fn b -> Enum.find_index(order, &(&1 == block_id(b))) || length(order) end)

  defp fold(_event, acc), do: acc

  defp block_id(block), do: Map.get(block, "id") || Map.get(block, :id)
end
