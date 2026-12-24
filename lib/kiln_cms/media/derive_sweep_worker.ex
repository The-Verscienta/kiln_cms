defmodule KilnCMS.Media.DeriveSweepWorker do
  @moduledoc """
  Asks again for media derivation that a storage outage left undone (#3295).

  `KilnCMS.Media.AVWorker` and `KilnCMS.Media.VariantWorker` are discarded
  after about a minute of failed attempts, but the item keeps its request
  (`KilnCMS.Media.Derivation`). Hourly by default
  (`config :kiln_cms, :media_derive_sweep_cron`,
  `KILN_MEDIA_DERIVE_SWEEP_CRON`; `false` disables), this enqueues them again:

    1. **Give up** on items whose last attempt was made 32 days or more after
       they were asked for, and is over. Age alone is not enough: an item
       restored from the trash or from an old backup, or one that waited while
       the sweep was off, is tried first.
    2. **Probe** each store that has items due, all at once: one byte of one
       of them, killed after 10 seconds. A store that doesn't answer, or isn't
       there (`KilnCMS.Storage.missing/3`), is skipped with one log line, and
       its items keep waiting, however long: they were not tried, and take no
       place of the others'. An image backend is not probed (it would
       mean fetching a whole image); it has the backoff, and its rate limit
       snoozes the job.
    3. **Enqueue** up to 50 items per site from the stores that answered,
       those waiting longest since their last attempt first. An item whose
       job is still waiting is left out: it takes no place and counts no
       attempt.

  Giving up logs one error naming the item and clears its request.
  `mix kiln.media.reprocess_av` (A/V) still finds it, and
  `mix kiln.media.regenerate_variants --all` runs every image again (without
  `--all` it skips GIFs and images that have variants from an earlier crop).

  Items that keep failing back off from 1 hour to 24, and each attempt sends
  them behind the ones not tried since, so they can't keep the rest waiting.

  ## Held uploads

  A held audio or video upload (`KilnCMS.Media.AVStripWorker`) whose metadata
  strip ran out of attempts is asked for again the same way (#3990): from an
  hour after its upload, at most 50 per site and run, only while its private
  store answers, each wait half as long as the upload has been held, up to 7
  days. Each strip enqueued here has one attempt, and the worker counts it on
  the row if it had the file and failed. Nothing is given up on here:
  `KilnCMS.Media.QuarantineReaper` removes an upload whose file is gone or
  whose strip keeps failing.

  None is asked for while the Local adapter's public directory looks away
  (`KilnCMS.Media.StoreProbe.public_dir_ready/1`): the strip could not store
  its copy, and the attempt would only lengthen the wait.

  ## Volume markers

  Each run marks the Local adapter's volumes that have no marker yet, and logs
  one that is away (`KilnCMS.Storage.LocalVolume`).

  ## Temporary files

  A worker that is killed (a timeout, a node going down) leaves its files in
  the temp directory: the download (`kiln-av-*`, `kiln-variant-*`), a strip's
  copies (`kiln-avstrip-*`), an encoded variant (`kiln-encode-*`), a poster
  frame (`kiln-poster-*`). Each run deletes
  those that nothing has written to for a day, on the node it runs on.

  ## Fails closed

  The reads run as `KilnCMS.Media.system/0` with `authorize_with: :error`: a
  lost grant raises instead of finding nothing pending. Each site is swept even
  when another fails; the job then raises, naming the sites that did.

  On the `:media_maintenance` queue, which a node of the previous release does
  not poll, and which holds no `:media` slot while it waits for a store.
  """
  use Oban.Worker,
    queue: :media_maintenance,
    max_attempts: 1,
    unique: [
      period: :infinity,
      fields: [:worker],
      states: [:scheduled, :available, :executing, :retryable, :suspended]
    ]

  require Ash.Expr
  require Ash.Sort
  require Logger

  alias KilnCMS.{CMS, Media, Storage}
  alias KilnCMS.Media.{Derivation, Ingest, StoreProbe}

  # A request's own job gets this long before the sweep steps in.
  @settle_hours 1
  @give_up_days 32
  @per_site 50
  # An hourly run a few seconds early must not push an hour's backoff to the
  # next one.
  @backoff_slack_minutes 5
  # Far past any job that writes one of these: 5 minutes for A/V, 2 hours for a
  # strip, and a job cut off by a crash is rescued after 3 hours. The name is
  # all of the prefix, a UUID and an extension.
  @stale_temp_hours 24
  @temp_name ~r/\Akiln-(av|avstrip|variant|encode|poster)-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}(\.[^\/]*)?\z/

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(45)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    run()
    :ok
  end

  @doc """
  One sweep. Returns how many items were enqueued and given up on, how many held
  uploads' strips were enqueued, and how many stores were skipped. Options, for a test: `:now` and `:probe_timeout_ms`.
  """
  @spec run(keyword()) :: %{
          enqueued: non_neg_integer(),
          given_up: non_neg_integer(),
          strips: non_neg_integer(),
          stores_skipped: non_neg_integer()
        }
  def run(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    remove_stale_temp_files()
    Storage.LocalVolume.establish_all()
    org_ids = KilnCMS.Accounts.list_org_ids()

    {given_up, failed} = each_site(org_ids, [], &give_up(&1, now))
    {due, failed} = each_site(org_ids, failed, &stores_with_due_items(&1, now))
    {held, failed} = each_site(org_ids, failed, &stores_with_held_uploads(&1, now))

    down =
      (due ++ held)
      |> Enum.flat_map(fn {_org_id, samples} -> samples end)
      |> unreachable_stores(Keyword.take(opts, [:probe_timeout_ms]))

    {enqueued, failed} = each_site(with_samples(due), failed, &enqueue_due(&1, now, down))
    unpublishable = unpublishable_stores(held)

    {strips, failed} =
      each_site(
        with_samples(held),
        failed,
        &enqueue_strips(&1, now, MapSet.union(down, unpublishable))
      )

    if failed != [] do
      raise "media derive sweep incomplete for sites #{inspect(failed |> Enum.uniq() |> Enum.reverse())}"
    end

    %{
      enqueued: total(enqueued),
      given_up: total(given_up),
      strips: total(strips),
      stores_skipped: down |> MapSet.union(unpublishable) |> MapSet.size()
    }
  end

  defp with_samples(sites), do: for({org_id, [_ | _]} <- sites, do: org_id)

  defp total(results), do: results |> Enum.map(&elem(&1, 1)) |> Enum.sum()

  # `fun` for each site; one that raises is logged and doesn't stop the others.
  defp each_site(org_ids, failed, fun) do
    {results, failed} =
      Enum.reduce(org_ids, {[], failed}, fn org_id, {results, failed} ->
        try do
          {[{org_id, fun.(org_id)} | results], failed}
        rescue
          error ->
            Logger.error("media derive sweep failed for site #{org_id}: #{inspect(error)}")
            {results, [org_id | failed]}
        end
      end)

    {Enum.reverse(results), failed}
  end

  # ── Give up ────────────────────────────────────────────────────────────────

  defp give_up(org_id, now) do
    @give_up_days
    |> CMS.list_media_derivation_given_up!(
      now,
      read_opts(org_id, sort: [derive_pending_since: :asc, id: :asc], limit: @per_site)
    )
    |> Enum.count(&abandon(&1, org_id))
  end

  defp abandon(item, org_id) do
    case CMS.abandon_media_derivation(item, %{}, actor: Media.system(), tenant: org_id) do
      {:ok, _item} ->
        Logger.error(
          "Media #{item.id} (#{item.filename}) of site #{org_id} has been waiting for its " <>
            "poster, duration or variants since #{item.derive_pending_since} and is given up " <>
            "on after #{item.derive_attempts} more attempt(s). Once " <>
            "#{Storage.describe(item, StoreProbe.copy(item))} is reachable, run " <>
            "mix kiln.media.reprocess_av (audio, video) or " <>
            "mix kiln.media.regenerate_variants --all (images)."
        )

        true

      # Asked for again, or finished, since the read.
      {:error, error} ->
        if Derivation.stale?(error), do: false, else: raise(error)
    end
  end

  # ── Probe ──────────────────────────────────────────────────────────────────

  # One due item per store of the site: any one shows whether the store
  # answers. A random one, so an object the store chokes on can't stand for it
  # on every run.
  defp stores_with_due_items(org_id, now) do
    now
    |> due(org_id,
      distinct: [:storage_profile_id, :image_backend, :audience],
      distinct_sort: [{Ash.Sort.expr_sort(fragment("random()")), :asc}]
    )
    |> Enum.uniq_by(&StoreProbe.store_of/1)
  end

  # Every held upload is in private storage.
  defp stores_with_held_uploads(org_id, now) do
    strip_due(now, org_id,
      distinct: [:storage_profile_id],
      distinct_sort: [{Ash.Sort.expr_sort(fragment("random()")), :asc}]
    )
  end

  defp unreachable_stores(samples, opts) do
    samples = Enum.uniq_by(samples, &StoreProbe.store_of/1)

    checked =
      case opts[:probe_timeout_ms] do
        nil -> StoreProbe.check(samples)
        timeout_ms -> StoreProbe.check(samples, timeout_ms)
      end

    # Any other verdict is an answer from the store.
    for {item, {:unreachable, reason}} <- checked, into: MapSet.new() do
      Logger.warning(
        "Media derive sweep: #{Storage.describe(item, StoreProbe.copy(item))} did not answer " <>
          "(#{reason}); its items wait for the next run."
      )

      StoreProbe.store_of(item)
    end
  end

  # The private stores whose uploads couldn't be published now: the operator's,
  # while the Local public directory is away. Asked once, as the directory is
  # one for all sites.
  defp unpublishable_stores(held) do
    operators =
      Enum.find_value(held, fn {_org_id, samples} ->
        Enum.find(samples, &is_nil(&1.storage_profile_id))
      end)

    with %{} <- operators,
         {:error, :public_volume_away} <- StoreProbe.public_dir_ready(operators) do
      Logger.warning(
        "Media derive sweep: #{Storage.describe(operators, :public)} looks like the mount " <>
          "point of a volume that isn't mounted; held uploads wait for the next run."
      )

      MapSet.new([StoreProbe.store_of(operators)])
    else
      _ready -> MapSet.new()
    end
  end

  # ── Enqueue ────────────────────────────────────────────────────────────────

  # The stores that are down are left out of the read, not of its result:
  # their items would otherwise fill the site's share on every run.
  defp enqueue_due(org_id, now, down) do
    now
    |> due(org_id,
      filter: Enum.map(down, &not_in_store/1),
      sort: [derive_attempted_at: :asc_nils_first, derive_pending_since: :asc, id: :asc],
      limit: @per_site
    )
    |> Enum.count(&enqueue(&1, org_id))
  end

  defp not_in_store(store), do: Ash.Expr.expr(not (^in_store(store)))

  defp in_store({profile_id, backend, private?}) do
    Ash.Expr.expr(
      is_not_distinct_from(storage_profile_id, ^profile_id) and
        is_not_distinct_from(image_backend, ^backend) and
        audience != :public == ^private?
    )
  end

  defp enqueue(item, org_id) do
    case Ingest.processing_job(item, [source: "sweep"] ++ sweep_job_opts()) do
      # Its type was changed to one with nothing to derive.
      nil ->
        Derivation.finish(item, %{}, org_id)
        false

      job ->
        enqueued?(Derivation.attempt_with_job(item, job, org_id), item)
    end
  end

  defp sweep_job_opts do
    [
      priority: 9,
      unique: [
        period: :infinity,
        keys: [:media_item_id],
        states: Oban.Job.unique_states(:incomplete)
      ]
    ]
  end

  defp enqueued?(result, item) do
    case result do
      :enqueued ->
        true

      # Someone else's job got there since the read.
      :duplicate ->
        false

      # Asked for again, or finished, since the read.
      {:error, reason} ->
        if Derivation.stale?(reason),
          do: false,
          else: raise("could not enqueue media #{item.id}: #{inspect(reason)}")
    end
  end

  # The strips of held uploads, from the private stores that answered.
  defp enqueue_strips(org_id, now, down) do
    down_profiles = for {profile_id, _backend, true} <- down, do: profile_id

    now
    |> strip_due(org_id,
      filter:
        Enum.map(
          down_profiles,
          &Ash.Expr.expr(not is_not_distinct_from(storage_profile_id, ^&1))
        ),
      sort: [derive_attempted_at: :asc_nils_first, inserted_at: :asc, id: :asc],
      limit: @per_site
    )
    |> Enum.count(&enqueue_strip(&1, org_id))
  end

  # One attempt: a counted strip is one run, and the next is the sweep's to
  # ask for.
  defp enqueue_strip(item, org_id) do
    job = Ingest.strip_job(item, [source: "sweep", max_attempts: 1] ++ sweep_job_opts())
    enqueued?(Derivation.strip_with_job(item, job, org_id), item)
  end

  # ── Temporary files ────────────────────────────────────────────────────────

  # Never fails the sweep. `lstat`, so a symlink is not a regular file.
  # `path` is a name listed from the temp directory that matched
  # `@temp_name`, never user input.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove_stale_temp_files do
    dir = System.tmp_dir!()
    cutoff = System.os_time(:second) - @stale_temp_hours * 3600

    with {:ok, names} <- File.ls(dir) do
      for name <- names,
          name =~ @temp_name,
          path = Path.join(dir, name),
          {:ok, %File.Stat{type: :regular, mtime: mtime}} <- [File.lstat(path, time: :posix)],
          mtime < cutoff do
        File.rm(path)
      end
    end

    :ok
  end

  # ── Reads ──────────────────────────────────────────────────────────────────

  defp due(now, org_id, query) do
    CMS.list_media_derivation_due!(
      DateTime.add(now, -@settle_hours, :hour),
      @give_up_days,
      DateTime.add(now, @backoff_slack_minutes, :minute),
      read_opts(org_id, query)
    )
  end

  defp strip_due(now, org_id, query) do
    CMS.list_media_strip_due!(
      DateTime.add(now, -@settle_hours, :hour),
      DateTime.add(now, @backoff_slack_minutes, :minute),
      read_opts(org_id, query)
    )
  end

  # `authorize_with: :error`: a refused read must fail the sweep, not report
  # that nothing is waiting.
  defp read_opts(org_id, query),
    do: [actor: Media.system(), tenant: org_id, authorize_with: :error, query: query]
end
