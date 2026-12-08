defmodule KilnCMS.Search.BlockEmbeddingWorker do
  @moduledoc """
  Re-indexes a document's block embeddings off the write path (Kiln v2 — D16).
  Enqueued on fire when semantic search is enabled. No-op otherwise / if the
  document is gone.
  """
  # Dedupe a fan-out of fire/refire jobs for the same document while pending.
  use Oban.Worker,
    queue: :search,
    max_attempts: 3,
    unique: [
      # `:infinity`, not a window (#3360): Oban measures the period from the
      # waiting job's `inserted_at`, and a snooze does not reset it, so a job
      # waiting behind a long run stopped absorbing enqueues after 60 s.
      # `states` limits the check to jobs that have not started.
      period: :infinity,
      # `:org_id` in the dedup key so the same doc in two orgs re-indexes
      # separately (epic #336).
      # `:force` too: a forced re-embed (`mix kiln.embed_all --blocks`) must not
      # be swallowed by an ordinary fire-path job for the same document, which
      # would skip every block whose text is unchanged.
      keys: [:org_id, :type, :id, :force],
      # Only jobs that have not read the document yet (#3360). A duplicate of
      # one of these loses nothing: it loads the blocks when it runs. An
      # `:executing` job has already loaded them, so a fire that lands while it
      # embeds must queue its own job, or the block vectors keep the older text.
      # The queued job waits for the running one (`KilnCMS.Jobs.OneAtATime`),
      # so the two never overlap and the newer read writes last.
      states: [:scheduled, :available, :retryable, :suspended]
    ]

  alias KilnCMS.{CMS, Search}
  alias KilnCMS.Search.BlockIndexer

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    with :ok <- KilnCMS.Jobs.OneAtATime.wait_turn(__MODULE__, job), do: run(job)
  end

  defp run(%Oban.Job{args: %{"org_id" => org_id, "type" => type, "id" => id} = args}) do
    if Search.semantic?() do
      org_id |> load(type, id) |> reindex(force: args["force"] == true)
    else
      :ok
    end
  end

  # Back-compat (epic #336): default the sole org for a job enqueued before
  # multi-tenancy (no `"org_id"`) instead of crashing across the deploy boundary.
  defp run(%Oban.Job{args: %{"type" => _, "id" => _} = args} = job) do
    run(%{job | args: Map.put(args, "org_id", KilnCMS.Accounts.default_org_id())})
  end

  # `"entry"` is the storage key every dynamic content type (D17) fires under.
  # Without this clause it fell to `:error`, and `reindex/1`'s catch-all turned
  # that into a silent `:ok` — so a dynamic entry never got a `BlockEmbedding`
  # row, and therefore never appeared as related content or a near-duplicate for
  # any document, forever. Everything downstream is already generic:
  # `BlockIndexer` keys on `Engine.document_type/1` and `Related` hydrates
  # through `ContentTypes.get_record/3`. Sibling of the same gap in
  # `MeilisearchWorker` (#1012), enqueued from the same `FireWorker` call.
  #
  # All three bypass the policies (#1402), like `MeilisearchWorker.load/3`:
  # a `Checks.SystemActor` clause on the `Content` read policy would be a
  # standing corpus-wide grant, where this is one id under one tenant, handed
  # here by the fire path. What the indexer then WRITES is actor-authorized —
  # see `KilnCMS.Search.BlockIndexer`.
  #
  # authorize?: false — one id under one tenant, from the fire path; no system content grant.
  defp load(org_id, "page", id), do: CMS.get_page(id, authorize?: false, tenant: org_id)
  # authorize?: false — one id under one tenant, from the fire path; no system content grant.
  defp load(org_id, "post", id), do: CMS.get_post(id, authorize?: false, tenant: org_id)
  # authorize?: false — one id under one tenant, from the fire path; no system content grant.
  defp load(org_id, "entry", id), do: CMS.get_entry(id, authorize?: false, tenant: org_id)
  defp load(_org_id, _type, _id), do: :error

  defp reindex({:ok, document}, opts) do
    {:ok, _count} = BlockIndexer.reindex(document, opts)
    :ok
  end

  defp reindex(_, _opts), do: :ok
end
