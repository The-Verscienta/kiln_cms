defmodule KilnCMS.Search.TagEmbeddingWorker do
  @moduledoc """
  Computes and stores a tag's name embedding off the write path — the
  `KilnCMS.Search.TagEmbedding` row the tag leg of `KilnCMS.Search.hybrid/3`
  ranks by. Enqueued by `KilnCMS.CMS.Changes.EnqueueTagEmbedding` on every
  tag create and rename, and by `mix kiln.embed_all` for backfill.

  Until now tag vectors were written lazily, by the tag-suggestion panel the
  first time it ranked a tag (`KilnCMS.Search.Related`); a leg that runs on
  every search cannot wait for that, so the row is written when the tag is.
  A no-op when semantic search is disabled, or the tag is gone.
  """
  use Oban.Worker,
    queue: :search,
    max_attempts: 3,
    unique: [
      # `:infinity`, not a window (#3360): Oban measures the period from the
      # waiting job's `inserted_at`, and a snooze does not reset it, so a job
      # waiting behind a long run stopped absorbing enqueues after 60 s.
      # `states` limits the check to jobs that have not started.
      period: :infinity,
      keys: [:org_id, :tag_id],
      # Only jobs that have not read the tag yet (#3360). A duplicate of one of
      # these loses nothing: it reads the name when it runs. An `:executing`
      # job has already read it, so a rename that lands while it embeds must
      # queue its own job, or the tag ranks by its old name. The queued job
      # waits for the running one (`KilnCMS.Jobs.OneAtATime`).
      states: [:scheduled, :available, :retryable, :suspended]
    ]

  alias KilnCMS.Search
  alias KilnCMS.Search.VectorCache

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    with :ok <- KilnCMS.Jobs.OneAtATime.wait_turn(__MODULE__, job), do: run(job)
  end

  defp run(%Oban.Job{args: %{"org_id" => org_id, "tag_id" => tag_id}}) do
    if Search.semantic?() do
      # Taxonomy is world-readable (published content references it), so the
      # tag read needs no bypass at all — an actorless authorized read returns
      # exactly the same row (#1402).
      case KilnCMS.CMS.get_tag(tag_id, tenant: org_id) do
        {:ok, %{name: name} = tag} when is_binary(name) -> store(tag, org_id)
        _gone -> :ok
      end
    else
      :ok
    end
  end

  # The embedder answering nothing for this name is skipped, not retried
  # forever: the tag simply does not rank until it is renamed or backfilled.
  defp store(tag, org_id) do
    case VectorCache.embed_document(tag.name) do
      vector when is_list(vector) ->
        KilnCMS.SearchIndex.upsert_tag_embedding!(
          %{tag_id: tag.id, name: tag.name, embedding: vector, embedded_at: DateTime.utc_now()},
          # `TagEmbedding` admits the search system actor by name (#1402);
          # nothing else writes that table.
          actor: KilnCMS.SystemActor.new(:search),
          tenant: org_id
        )

        :ok

      _none ->
        :ok
    end
  end
end
