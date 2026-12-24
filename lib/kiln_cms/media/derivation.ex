defmodule KilnCMS.Media.Derivation do
  @moduledoc """
  The record of derivation still owed to a `MediaItem` (#3295).

  A poster, a duration, a set of variants: each is one background job, and a
  job is discarded after about a minute of failed attempts. On its own that
  loses the work whenever storage is out for longer. So the *request* is kept
  on the row:

    * `request/2` stamps `derive_pending_since` wherever derivation is asked
      for (upload, rotate, focal point, un-gating, a bulk run);
    * `finish/3` clears it when a worker's run is **complete**, together with
      whatever the run derived. "Complete" includes a file with nothing to
      derive, one that can't be read as media, and one that is gone from a store
      that is there; it excludes a read, a write or a store that failed;
    * `KilnCMS.Media.DeriveSweepWorker` asks again for what is still stamped.

  The timestamp is also the request's identity. A run that finishes after a
  newer request was made matches nothing and leaves it pending
  (`KilnCMS.CMS.Changes.SameDerivationRequest`).

  Rows from before the columns existed hold no request, whatever they lack.
  `mix kiln.media.reprocess_av` and `mix kiln.media.regenerate_variants` find
  those by their missing output, and make requests of them.
  """

  alias KilnCMS.{CMS, Media, Repo}

  require Logger

  @doc """
  Records that `item` needs deriving. The caller still enqueues the job.

  Never fails its caller: without the stamp the job runs as before, and only
  the sweep's second chance is lost. `tenant` is for an item read without its
  `org_id`.
  """
  @spec request(struct(), Ash.UUID.t() | nil) :: :ok
  def request(item, tenant \\ nil) do
    case stamp(item, tenant || item.org_id) do
      {:ok, _stamped} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Media #{item.id}: could not record that it needs deriving (#{inspect(reason)}). " <>
            "Its job is still queued, but nothing asks again if that job fails."
        )

        :ok
    end
  end

  @doc """
  `request/2` and the insert of `job` as one, for a bulk run: a job Oban
  finds already there leaves the item's current request alone, so nothing is
  left pending with no job to answer it.
  """
  @spec request_with_job(struct(), Oban.Job.changeset(), Ash.UUID.t()) ::
          :enqueued | :duplicate | {:error, term()}
  def request_with_job(item, job, tenant), do: with_job(job, fn -> stamp(item, tenant) end)

  @doc """
  The sweep's: records an attempt and inserts its `job` as one, so an attempt
  is never counted without a job of its own. `{:error, _}` is `stale?/1` when
  the request was answered or replaced since the read.
  """
  @spec attempt_with_job(struct(), Oban.Job.changeset(), Ash.UUID.t()) ::
          :enqueued | :duplicate | {:error, term()}
  def attempt_with_job(item, job, tenant) do
    with_job(job, fn ->
      CMS.record_media_derivation_attempt(item, %{}, actor: Media.system(), tenant: tenant)
    end)
  end

  @doc """
  The same for a held upload's metadata strip (#3990): stamps the attempt and
  inserts its `job` as one. The strip counts itself
  (`KilnCMS.Media.AVStripWorker`).
  """
  @spec strip_with_job(struct(), Oban.Job.changeset(), Ash.UUID.t()) ::
          :enqueued | :duplicate | {:error, term()}
  def strip_with_job(item, job, tenant) do
    with_job(job, fn ->
      CMS.record_media_strip_attempt(item, %{}, actor: Media.system(), tenant: tenant)
    end)
  end

  defp with_job(job, write) do
    Repo.transaction(fn ->
      with {:ok, _written} <- write.(),
           {:ok, %Oban.Job{conflict?: false}} <- Oban.insert(job) do
        :enqueued
      else
        {:ok, %Oban.Job{conflict?: true}} -> Repo.rollback(:duplicate)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, :enqueued} -> :enqueued
      {:error, :duplicate} -> :duplicate
      {:error, reason} -> {:error, reason}
    end
  end

  defp stamp(item, tenant),
    do: CMS.request_media_derivation(item, %{}, actor: Media.system(), tenant: tenant)

  @doc """
  Records a complete run over `item`, as the worker read it: writes `attrs`
  and clears the request, in one statement.

  `:superseded` when the row moved on meanwhile (a newer request, another
  file, no longer public, purged, or already finished by a second job). The
  caller then deletes the files it stored: the row doesn't name them.
  """
  @spec finish(struct(), map(), Ash.UUID.t()) :: :ok | :superseded | {:error, term()}
  def finish(item, attrs, tenant) do
    case complete(item, attrs, tenant) do
      {:ok, _item} -> :ok
      {:error, error} -> if stale?(error), do: :superseded, else: {:error, error}
    end
  end

  @doc """
  The write of `finish/3`, with its own result: a row that moved on is a
  `StaleRecord` (`stale?/1`). For `KilnCMS.Media.VariantFiles.record/3`.
  """
  @spec complete(struct(), map(), Ash.UUID.t()) :: {:ok, struct()} | {:error, term()}
  def complete(item, attrs, tenant),
    do: CMS.complete_media_derivation(item, attrs, actor: Media.system(), tenant: tenant)

  @doc "Whether `error` is a write whose row had moved on (`StaleRecord`)."
  @spec stale?(term()) :: boolean()
  def stale?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))

  def stale?(_error), do: false
end
