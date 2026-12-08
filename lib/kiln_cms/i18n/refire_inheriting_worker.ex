defmodule KilnCMS.I18n.RefireInheritingWorker do
  @moduledoc """
  Re-fires every published translation that could inherit a value along the
  locale fallback chain, after a site's chain changes (#1327).

  A `:fallback` field is filled at fire time from the first sibling along
  `KilnCMS.I18n.Fallback.chain/4`, so a fired artifact carries the answer the
  chain gave *when it was fired*. Saving the chain at `/editor/locales` busts
  the delivery caches (`KilnCMS.CMS.Changes.BustLocaleSettings`), which fixes
  the live-rendered page, but not the artifacts. This re-fires them.

  Only the content types that declare a `:fallback` field are walked — a
  record attribute in the type's `localization:` option, a custom field, or
  any registered block with a `localized: :fallback` field — and only their
  published, non-default-locale rows (the default locale's chain is never
  walked: it is the end of every chain that does not say otherwise). A site
  that declares nothing queues nothing.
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
      keys: [:org_id],
      # Only jobs that have not started (#3360). A running job may already have
      # queued fires that ran on the old chain, so a chain saved while it runs
      # must queue its own job, or those translations keep the old fallback
      # values. The fires it queues dedupe per document, so a second run only
      # repeats the ones that have already started. The queued job waits for
      # the running one (`KilnCMS.Jobs.OneAtATime`).
      states: [:scheduled, :available, :retryable, :suspended]
    ]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Firing.Engine
  alias KilnCMS.Firing.FireWorker
  alias KilnCMS.I18n.FieldLocalization

  @doc "Queue the re-fire for `org_id`."
  @spec enqueue(Ash.UUID.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(org_id), do: %{"org_id" => org_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    with :ok <- KilnCMS.Jobs.OneAtATime.wait_turn(__MODULE__, job), do: run(job)
  end

  defp run(%Oban.Job{args: %{"org_id" => org_id}}) do
    org_id
    |> ContentTypes.all_for_org()
    |> Enum.filter(&FieldLocalization.inherits?(&1.resource, definitions(&1, org_id)))
    |> Enum.flat_map(&published_translations(&1, org_id))
    # A change: a fire already running may have read the old chain.
    |> FireWorker.enqueue_backfill(change: true)

    :ok
  end

  defp definitions(%{source: :dynamic, definition: definition}, org_id),
    do: CMS.field_definitions_for_definition!(definition.id, actor: actor(), tenant: org_id)

  defp definitions(%{type: type}, org_id),
    do: CMS.field_definitions_for!(type, actor: actor(), tenant: org_id)

  defp published_translations(ct, org_id) do
    default = FieldLocalization.source_locale()

    ct
    |> ContentTypes.list!(
      tenant: org_id,
      # authorize?: false — a background re-fire with no actor, pinned to this
      # tenant and to published rows; only ids leave this function.
      authorize?: false,
      query: [filter: [state: :published]]
    )
    |> Enum.reject(&(&1.locale == default))
    |> Enum.map(&{org_id, Engine.document_type(&1), &1.id})
  end

  defp actor, do: KilnCMS.SystemActor.new(:localization)
end
