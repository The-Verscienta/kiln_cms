defmodule KilnCMS.Firing.FireWorker do
  @moduledoc """
  Fires a just-published document into per-surface artifacts **off the publish
  request path** (decision D9, perf #201).

  Enqueued by `KilnCMS.CMS.Changes.FireArtifacts` after the publish transition
  commits, so the publish action returns immediately instead of blocking on a
  per-surface render + artifact upserts + reference rebuild. Delivery and the
  artifact API fall back to a live render on a cache/artifact miss, so content
  is still served in the brief window before the artifact lands.

  Mirrors the firing the change used to do synchronously: fire, invalidate
  referrers (which fans out `RefireWorker`), and enqueue per-block embedding +
  Meilisearch indexing.

  A job carrying `"withdrawal" => true` was queued by a write that left a live
  document gated or locked (`KilnCMS.CMS.Changes.FireArtifacts`). It fires the
  same way, and marks its wave so every referrer's cached page is dropped on
  every node (`KilnCMS.Firing.RefireWorker`, "Which nodes drop the page").
  """

  # The states in which a job for a document means "a fire is coming". Named
  # once, because `enqueue_backfill/2` must dedupe by exactly the same rule the
  # `unique` option below applies to a single insert.
  #
  # Only jobs that have not read the document yet (#3360). A duplicate of one of
  # these loses nothing: it loads the published row when it runs, so it fires
  # the newer content. An `:executing` job has already loaded it, so a publish
  # that lands while it renders must queue its own fire, or the artifacts keep
  # the older body until the next one. The queued fire waits for the running
  # one (`KilnCMS.Jobs.OneAtATime`), so one fire runs and at most one waits per
  # document, and two never interleave their artifact writes.
  @pending_states [:scheduled, :available, :retryable, :suspended]

  # A read miss (no artifact, or one fired at an older format) carries no
  # change: any fire of the current row answers it, the running one included.
  # So it dedupes against `:executing` too, and a hot document that misses
  # while its fire runs queues nothing more.
  @read_miss_states [:executing | @pending_states]

  # What two fires must not run beside each other for: the document they
  # write. Narrower than the unique key, which keeps a withdrawal's fire apart
  # from an ordinary one; both write the same artifacts, so they take turns.
  @turn_keys [:org_id, :type, :id]

  use Oban.Worker,
    queue: :firing,
    max_attempts: 3,
    unique: [
      # `:infinity`, not a window: Oban measures the period from the pending
      # job's `inserted_at`, so with `period: 60` a queue more than a minute
      # behind stopped deduplicating at all and every new insert went through,
      # which is exactly when a backlog needs it. `states` below already
      # limits the check to jobs that have not started, so a fire after the
      # last one started is still queued.
      period: :infinity,
      # `:org_id` in the dedup key so the same `{type, id}` in two orgs isn't
      # collapsed into one job (epic #336).
      #
      # `"withdrawal"` is in it (set only by a write that narrowed who may
      # read the document, `Changes.FireArtifacts`), so a pending fire of an
      # ordinary edit never absorbs that write's, whose wave must bust every
      # node. Oban compares only the keys the new job has: a fire without it
      # is still absorbed by any pending fire, a withdrawal's included.
      keys: [:org_id, :type, :id, :withdrawal],
      # `:cancelled` was in this list so a burst of reads against an orphan row
      # collapsed into one job rather than one per read (#664). It is out again
      # (#1025), because a cancelled job is a decision NOT to fire, and deduping
      # a fresh request against it turns "we looked and there was nothing" into
      # "we will never look again".
      #
      # That is the issue's own scenario: trash a published document, let any
      # `FireWorker` run in the window (a read miss, an oEmbed resolve, the
      # sweep, or the publish's own job arriving late) — it finds no published
      # row, purges and cancels — then restore within 60s and the restore's
      # enqueue collides with that cancelled row. The document comes back live
      # with no artifacts and nothing retries.
      #
      # The thundering herd it guarded against is bounded anyway: `purge_orphan/3`
      # deletes the artifacts, so the cache misses that drove the drip stop.
      states: @pending_states
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias KilnCMS.Firing.{Engine, References}
  alias KilnCMS.Jobs.OneAtATime

  @doc """
  The `unique` override for a fire enqueued on a read miss:
  `FireWorker.new(args, unique: FireWorker.read_miss_unique())`. A read miss
  needs a fire of the current row, which a running fire already is, so a
  running fire absorbs it.
  """
  @spec read_miss_unique() :: keyword()
  def read_miss_unique, do: [states: @read_miss_states]

  @doc """
  Queue a fire for every document in `targets` — `{org_id, type, id}` — that
  has no fire pending already, in one insert. Returns how many were queued.

  For a caller that found several documents without artifacts at once (a
  `/api/sync` page, #1621): one job per document, not one per request.

  `Oban.insert_all/1` skips the `unique` check, so the dedup is done here
  instead, by the same key and states: one read of the pending jobs for these
  ids, then an insert of the rest. Two requests racing between the read and
  the insert can each queue the same document; that costs a redundant fire,
  which is idempotent (artifacts upsert), never a missed one.

  By default the targets are read misses, and a fire already running counts
  as pending (`read_miss_unique/0`). A caller carrying a change the running
  fire may have read too early (a shared value copied into a sibling, a new
  fallback chain) passes `change: true`, and only a fire that has not started
  absorbs it.
  """
  @spec enqueue_backfill([{Ash.UUID.t(), atom() | String.t(), Ash.UUID.t()}], keyword()) ::
          non_neg_integer()
  def enqueue_backfill(targets, opts \\ [])

  def enqueue_backfill([], _opts), do: 0

  def enqueue_backfill(targets, opts) do
    wanted =
      targets
      |> Enum.map(fn {org_id, type, id} ->
        {to_string(org_id), to_string(type), to_string(id)}
      end)
      |> Enum.uniq()

    ids = Enum.map(wanted, &elem(&1, 2))

    states =
      if Keyword.get(opts, :change, false),
        do: Enum.map(@pending_states, &to_string/1),
        else: Enum.map(@read_miss_states, &to_string/1)

    worker = inspect(__MODULE__)

    pending =
      from(j in Oban.Job,
        where:
          j.worker == ^worker and j.state in ^states and
            fragment("?->>'id'", j.args) in ^ids,
        select:
          {fragment("?->>'org_id'", j.args), fragment("?->>'type'", j.args),
           fragment("?->>'id'", j.args)}
      )
      |> KilnCMS.Repo.all()
      |> MapSet.new()

    jobs =
      for {org_id, type, id} = target <- wanted, not MapSet.member?(pending, target) do
        new(%{"org_id" => org_id, "type" => type, "id" => id})
      end

    if jobs != [], do: Oban.insert_all(jobs)
    length(jobs)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    with :ok <- OneAtATime.wait_turn(__MODULE__, job, keys: @turn_keys), do: run(job)
  end

  defp run(%Oban.Job{args: %{"org_id" => org_id, "type" => type_str, "id" => id} = args}) do
    case References.type_atom(type_str) do
      nil -> {:cancel, "no content type answers to #{inspect(type_str)}"}
      type -> fire(org_id, type, id, fire_opts(args), announcement(args), withdrawal?(args))
    end
  end

  # Back-compat (epic #336): a job enqueued by the pre-multi-tenancy release has
  # no `"org_id"` in its args. Rather than FunctionClauseError → retry → discard
  # across the deploy boundary, default it to the sole (default) org and
  # re-dispatch. Safe while the single-org rollout guard holds.
  defp run(%Oban.Job{args: %{"type" => _, "id" => _} = args} = job) do
    run(%{job | args: Map.put(args, "org_id", KilnCMS.Accounts.default_org_id())})
  end

  # Whether the write that queued this fire narrowed who may read the
  # document (`Changes.FireArtifacts`). Its wave then drops each referrer's
  # cached page on every node (`KilnCMS.Firing.RefireWorker`, "Which nodes
  # drop the page"). Absent means no: read misses, sweeps, backfills and
  # requested re-fires queue this worker without the key and withdraw
  # nothing, so a job from before the key existed is run as they are.
  defp withdrawal?(args), do: Map.get(args, "withdrawal") == true

  # One clause per outcome of the load, because they are four different
  # situations and used to be one (#664).
  defp fire(org_id, type, id, opts, announcement, withdrawal?) do
    case References.load_published(org_id, type, id) do
      {:ok, document} ->
        # `fire/2` reads the tenant off `document.org_id`; the wave + indexing carry
        # `org_id` explicitly so their reads/jobs stay scoped to this org.
        Engine.fire(document, opts)

        References.invalidate(org_id, type, id, [References.key(type, id)],
          withdrawal: withdrawal?
        )

        enqueue_indexing(org_id, type, id, document)
        if announcement, do: announce_refire(org_id, document, announcement)
        :ok

      :absent ->
        purge_orphan(org_id, type, id)

      :unknown_type ->
        {:cancel, "no compiled resource for #{inspect(type)}"}

      {:error, reason} ->
        # The read failed — which says nothing about whether the document is
        # there. Retrying is the point: this used to answer `:ok`, so a
        # just-published document whose load hit a blip never fired at all and
        # `max_attempts` never engaged. Nothing re-enqueues it either, because
        # the read path's stale check needs an artifact row that was never
        # written.
        {:error, reason}
    end
  rescue
    error ->
      # A render crash. Now an error rather than `:ok`, so Oban retries it and
      # then *discards* it visibly instead of recording three successes that did
      # nothing. Bounded by `max_attempts`.
      Logger.error("Firing failed for #{inspect(id)}: #{inspect(error)}")
      {:error, error}
  end

  # The date the enqueuing write pinned for computed fields' `today()`
  # (`Changes.FireArtifacts`), so the artifact derives what that write stored
  # even when this job runs after midnight. A job without one (a publish from
  # an older release, a backfill) fires on the site's current date; a value
  # that isn't a date is ignored the same way rather than failing the fire.
  defp fire_opts(%{"today" => iso}) when is_binary(iso) do
    case Date.from_iso8601(iso) do
      {:ok, date} -> [today: date]
      {:error, _reason} -> []
    end
  end

  defp fire_opts(_args), do: []

  # Who hears about this fire once it lands: `nil` for a publish's job (its
  # action has dispatched already) and a silent sweep; `:full` for a requested
  # re-fire; `:delivery` for a notifying sweep (`KilnCMS.Firing.Sweep.run/1`).
  # A requested re-fire wins if a job ever carried both.
  defp announcement(%{"refire" => true}), do: :full
  defp announcement(%{"announce" => "delivery"}), do: :delivery
  defp announcement(_args), do: nil

  # A re-fire changed what delivery serves without an edit, so it does here
  # what an edit's own changes would have: drop the delivery cache memoized
  # under the document's slug, and dispatch `<type>.updated`, its payload
  # marked `"reason" => "refire"` (#2463) so a receiver can tell it from an
  # edit. After the fire, so whatever refetches on the event gets the new body.
  #
  # A requested re-fire (`KilnCMS.Firing.refire/3`, #2048) is announced like an
  # edit: the webhooks, automation, federation and the CDN purge. A notifying
  # sweep re-fires every published document at once, so it reaches only the
  # webhook endpoints and the change feed (`KilnCMS.Webhooks.dispatch/4`'s
  # `announce: :delivery`) — not every "on updated" rule, not the site's
  # followers, and not a CDN purge per document.
  defp announce_refire(org_id, document, announcement) do
    KilnCMS.Cache.bust(org_id, Engine.public_type(document), document.slug)

    KilnCMS.CMS.Changes.NotifyWebhooks.notify(document, "updated",
      reason: "refire",
      announce: announcement
    )
  end

  # The document is settled-gone, so its artifacts are garbage: this is exactly
  # what `KilnCMS.CMS.Changes.DeleteArtifacts` intends on unpublish, and rows
  # survive it because that purge is best-effort inside a `try/rescue`.
  #
  # Deleting here is what makes the drip converge (#664). Before this, the row
  # stayed stale, so the next cache miss re-enqueued — forever, one job per
  # cache expiry, with no failed job and nothing marking the row as hopeless.
  # Cancelling alone would not have done it: the unique window is 60s and the
  # firing cache TTL is an hour, so the dedup never overlaps the next enqueue.
  #
  # Safe only because `:absent` now means *settled* absence. While it also
  # covered "the read blew up", purging here would have deleted live artifacts
  # for a published document during a connection blip.
  defp purge_orphan(org_id, type, id) do
    Engine.purge(org_id, type, id)
    {:cancel, "no published #{type} #{inspect(id)}; purged its orphaned artifacts"}
  end

  defp enqueue_indexing(org_id, type, id, document) do
    # Re-index per-block embeddings for the fired content (decision D16).
    if KilnCMS.Search.semantic?() do
      %{"org_id" => org_id, "type" => to_string(type), "id" => id}
      |> KilnCMS.Search.BlockEmbeddingWorker.new()
      |> Oban.insert()
    end

    # Keep the optional Meilisearch index in step (Phase 6) — the site's own
    # instance or the operator's (#1558). No-op when the site uses neither.
    if KilnCMS.Search.Meilisearch.enabled_for?(org_id) do
      %{"org_id" => org_id, "op" => meili_op(document), "type" => to_string(type), "id" => id}
      |> KilnCMS.Search.MeilisearchWorker.new()
      |> Oban.insert()
    end

    :ok
  end

  # The op is chosen HERE, from the document that was just fired, rather than
  # left for the worker to discover — and that is a correctness requirement, not
  # an optimisation.
  #
  # `MeilisearchWorker` refuses to index anything not public to an anonymous
  # visitor and turns it into a removal (#1006), so an upsert would reach the
  # right answer on its own. But the worker's uniqueness key is
  # `{org_id, op, type, id}`, and until #3360 its unique states included
  # `:executing`: an upsert enqueued because a document was just gated was
  # deduped against an upsert already running for the same document — one that
  # loaded the record while it was still public. That job wrote the public body
  # and finished, and nothing re-enqueued, because only a fire does.
  #
  # A removal is a different op, so it is never deduped against an upsert at
  # all. The worker's own check stays as the second line of defence, for a
  # document gated between this enqueue and that job running.
  defp meili_op(document) do
    if KilnCMS.CMS.Audiences.public_to_anonymous?(document), do: "upsert", else: "delete"
  end
end
