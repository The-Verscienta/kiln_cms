defmodule KilnCMS.I18n.SharedFieldsWorker do
  @moduledoc """
  Runs field-level localization's follow-up to a publish (#1327), off the
  request path: enqueued by `KilnCMS.I18n.Changes.EnqueueSharedFields` after a
  locale variant publishes, or is edited while live.

  Two things, both no-ops on a type that opted nothing in:

    1. **Shared values.** When the published variant is the source (the
       default locale), its `:shared` values are copied into every sibling
       (`KilnCMS.I18n.SharedFields.sync/3`). When it is another locale, it
       takes the published source's current values, so a translation that goes
       live after the source changed is not left behind.
    2. **Inherited values.** A sibling whose `:fallback` fields inherit from
       this variant shows this variant's values, so every *published* sibling
       is re-fired (`KilnCMS.Firing.FireWorker`, which dedups per document).

  On the `:firing` queue, deduplicated per `{org, type, id}` like the fire
  jobs it sits beside.
  """
  use Oban.Worker,
    queue: :firing,
    max_attempts: 3,
    unique: [
      # `:infinity`, not a window (#3360): Oban measures the period from the
      # waiting job's `inserted_at`, and a snooze does not reset it, so a job
      # waiting behind a long run stopped absorbing enqueues after 60 s.
      # `states` limits the check to jobs that have not started.
      period: :infinity,
      keys: [:org_id, :type, :id],
      # Only jobs that have not read the variant yet (#3360). A duplicate of one
      # of these loses nothing: it loads the published row when it runs. An
      # `:executing` job has already loaded it, so an edit that lands while it
      # copies must queue its own job, or the siblings keep the older shared
      # values. The queued job waits for the running one
      # (`KilnCMS.Jobs.OneAtATime`), so two jobs for the same variant never
      # copy at once. Jobs for two variants of one group are different keys
      # and are not ordered against each other, as before.
      states: [:scheduled, :available, :retryable, :suspended]
    ]

  alias KilnCMS.Firing.References
  alias KilnCMS.I18n.FieldLocalization
  alias KilnCMS.I18n.SharedFields

  @doc "Queue the follow-up for a variant that has just published or changed while live."
  @spec enqueue(struct()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(record) do
    %{
      "org_id" => record.org_id,
      "type" => to_string(KilnCMS.Firing.Engine.document_type(record)),
      "id" => record.id
    }
    |> new()
    |> Oban.insert()
  end

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    with :ok <- KilnCMS.Jobs.OneAtATime.wait_turn(__MODULE__, job), do: run(job)
  end

  defp run(%Oban.Job{args: %{"org_id" => org_id, "type" => type, "id" => id}}) do
    case References.type_atom(type) do
      nil -> :ok
      type -> run(org_id, type, id)
    end
  end

  defp run(org_id, type, id) do
    case References.load_published(org_id, type, id) do
      {:ok, record} ->
        definitions = definitions(record)

        if FieldLocalization.any?(record, definitions),
          do: follow_up(record, definitions),
          else: :ok

      settled when settled in [:absent, :unknown_type] ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp follow_up(record, definitions) do
    with {:ok, _written} <- sync(record, definitions) do
      refire_siblings(record)
    end
  end

  # The source's values are read AFTER the definitions (#3876). The copy drops
  # from a sibling every shared key the source does not hold
  # (`SharedFields.plan/5`), so a source read before a field rename, judged by
  # definitions read after it, would take the renamed value from every
  # translation. The other way round, the copy names a key neither side holds
  # any more, leaves the values alone, and the source's change reaches nobody:
  # so the definitions are read once more, and the job retries when a field has
  # come, gone or changed its name in between. A rename after that is caught by
  # the copy's own write, which is refused (`KilnCMS.CMS.FieldValueLock`).
  defp sync(record, definitions) do
    with {:ok, source, opts} <- current_source(record),
         :ok <- same_fields(source, definitions) do
      SharedFields.sync(source, definitions, opts)
    else
      :none -> {:ok, 0}
      {:error, reason} -> {:error, reason}
    end
  end

  defp current_source(record) do
    if FieldLocalization.source?(record) do
      type = KilnCMS.Firing.Engine.document_type(record)

      case References.load_published(record.org_id, type, record.id) do
        {:ok, source} -> {:ok, source, []}
        # Unpublished (or gone) since the first read: it shares nothing now.
        settled when settled in [:absent, :unknown_type] -> :none
        {:error, reason} -> {:error, reason}
      end
    else
      case SharedFields.source(record) do
        nil -> :none
        source -> {:ok, source, [only: record.id]}
      end
    end
  end

  defp same_fields(source, definitions) do
    if names(definitions(source)) == names(definitions),
      do: :ok,
      else: {:error, "the custom fields changed while their shared values were being copied"}
  end

  defp names(definitions), do: MapSet.new(definitions, &{&1.id, &1.name})

  defp definitions(record),
    do: FieldLocalization.definitions(record, KilnCMS.SystemActor.new(:localization))

  defp refire_siblings(record) do
    targets =
      for sibling <- SharedFields.siblings(record),
          sibling.state == :published,
          do: {sibling.org_id, KilnCMS.Firing.Engine.document_type(sibling), sibling.id}

    # A change: a sibling fire already running may have read the old values.
    KilnCMS.Firing.FireWorker.enqueue_backfill(targets, change: true)
    :ok
  end
end
