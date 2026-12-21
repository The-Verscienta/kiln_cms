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
       there (`KilnCMS.Storage.missing/2`), is skipped with one log line, and
       its items keep their place. An image backend is not probed (it would
       mean fetching a whole image); it has the backoff, and its rate limit
       snoozes the job.
    3. **Give up on a store that never came back**: items pending for 180
       days whose store did not answer this run either. They can't be tried,
       so step 1 never reaches them.
    4. **Enqueue** up to 50 items per site from the stores that answered,
       those waiting longest since their last attempt first. An item whose
       job is still waiting is left out: it takes no place and counts no
       attempt.

  Giving up logs one error naming the item and clears its request.
  `mix kiln.media.reprocess_av` (A/V) and
  `mix kiln.media.regenerate_variants` (images) still find it.

  Items that keep failing back off from 1 hour to 24, and each attempt sends
  them behind the ones not tried since, so they can't keep the rest waiting.

  ## Temporary files

  A worker that is killed (a timeout, a node going down) leaves its download
  in the temp directory. Each run deletes `kiln-av-*` and `kiln-variant-*`
  files there that nothing has written to for a day, on the node it runs on.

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
  alias KilnCMS.Media.{Derivation, Ingest}

  # A request's own job gets this long before the sweep steps in.
  @settle_hours 1
  @give_up_days 32
  @lost_store_days 180
  @per_site 50
  @probe_timeout_ms 10_000
  @probe_concurrency 10
  # An hourly run a few seconds early must not push an hour's backoff to the
  # next one.
  @backoff_slack_minutes 5
  # Far past any job that writes one of these: 5 minutes for A/V, and a job
  # cut off by a crash is rescued after 3 hours. The name is all of the
  # prefix, a UUID and an extension, so `kiln-avstrip-*` doesn't match.
  @stale_temp_hours 24
  @temp_name ~r/\Akiln-(av|variant)-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}(\.[^\/]*)?\z/

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(45)

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    run()
    :ok
  end

  @doc """
  One sweep. Returns how many items were enqueued and given up on, and how many
  stores were skipped. Options, for a test: `:now` and `:probe_timeout_ms`.
  """
  @spec run(keyword()) :: %{
          enqueued: non_neg_integer(),
          given_up: non_neg_integer(),
          stores_skipped: non_neg_integer()
        }
  def run(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    remove_stale_temp_files()
    org_ids = KilnCMS.Accounts.list_org_ids()

    {given_up, failed} = each_site(org_ids, [], &give_up(&1, now))
    {due, failed} = each_site(org_ids, failed, &stores_with_due_items(&1, now))

    down =
      due
      |> Enum.flat_map(fn {_org_id, samples} -> samples end)
      |> unreachable_stores(Keyword.get(opts, :probe_timeout_ms, @probe_timeout_ms))

    waiting = for {org_id, [_ | _]} <- due, do: org_id
    {lost, failed} = each_site(waiting, failed, &give_up_lost(&1, now, down))
    {enqueued, failed} = each_site(waiting, failed, &enqueue_due(&1, now, down))

    if failed != [] do
      raise "media derive sweep incomplete for sites #{inspect(failed |> Enum.uniq() |> Enum.reverse())}"
    end

    %{
      enqueued: total(enqueued),
      given_up: total(given_up ++ lost),
      stores_skipped: MapSet.size(down)
    }
  end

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

  # Nothing here can be tried, so age decides, far beyond the 32 days: a store
  # that is only away for this run costs an item its request only if it has
  # been pending for half a year.
  defp give_up_lost(org_id, now, down) do
    cutoff = DateTime.add(now, -@lost_store_days, :day)

    down
    |> Enum.flat_map(fn store ->
      due(now, org_id,
        filter: [in_store(store), Ash.Expr.expr(derive_pending_since < ^cutoff)],
        sort: [derive_pending_since: :asc, id: :asc],
        limit: @per_site
      )
    end)
    |> Enum.count(&abandon(&1, org_id))
  end

  defp abandon(item, org_id) do
    case CMS.abandon_media_derivation(item, %{}, actor: Media.system(), tenant: org_id) do
      {:ok, _item} ->
        Logger.error(
          "Media #{item.id} (#{item.filename}) of site #{org_id} has been waiting for its " <>
            "poster, duration or variants since #{item.derive_pending_since} and is given up " <>
            "on after #{item.derive_attempts} more attempt(s). Once " <>
            "#{Storage.describe(item, copy(item))} is reachable, run " <>
            "mix kiln.media.reprocess_av (audio, video) or " <>
            "mix kiln.media.regenerate_variants (images)."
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
    |> Enum.uniq_by(&store_of/1)
  end

  # `private?` too: the two copies are in different buckets.
  defp store_of(item),
    do: {item.storage_profile_id, item.image_backend, Media.private_original?(item)}

  defp unreachable_stores(samples, timeout_ms) do
    samples = Enum.uniq_by(samples, &store_of/1)

    KilnCMS.TaskSupervisor
    |> Task.Supervisor.async_stream_nolink(samples, &probe/1,
      max_concurrency: @probe_concurrency,
      timeout: timeout_ms,
      on_timeout: :kill_task
    )
    |> Enum.zip(samples)
    |> Enum.flat_map(fn {result, item} ->
      case verdict(result, copy(item)) do
        :reachable ->
          []

        {:unreachable, reason} ->
          Logger.warning(
            "Media derive sweep: #{Storage.describe(item, copy(item))} did not answer " <>
              "(#{reason}); its items wait for the next run."
          )

          [store_of(item)]
      end
    end)
    |> MapSet.new()
  end

  defp probe(%{image_backend: name}) when is_binary(name), do: :reachable

  defp probe(item) do
    if Media.private_original?(item),
      do: Storage.fetch_private_range(item.storage_key, 0, 0, item),
      else: Storage.fetch_range(item.storage_key, 0, 0, item)
  end

  defp verdict({:exit, :timeout}, _copy), do: {:unreachable, "timeout"}
  defp verdict({:exit, _reason}, _copy), do: {:unreachable, "crashed"}
  defp verdict({:ok, :reachable}, _copy), do: :reachable
  defp verdict({:ok, {:ok, _range}}, _copy), do: :reachable

  defp verdict({:ok, {:error, reason}}, copy) do
    case Storage.missing(reason, copy) do
      :store -> {:unreachable, "no such bucket, or an empty directory"}
      nil -> refusal(reason)
      _the_file -> :reachable
    end
  end

  # An answer about the one object is still an answer from the store, a `404`
  # that doesn't say what is missing included. The status alone is logged,
  # never the store's response body.
  defp refusal({:http_error, status, _response}) when status >= 500 or status == 429,
    do: {:unreachable, "HTTP #{status}"}

  defp refusal({:http_error, _status, _response}), do: :reachable
  defp refusal({:range_not_satisfiable, _total}), do: :reachable
  defp refusal({:no_content_range, _first}), do: :reachable
  defp refusal(reason) when reason in [:range_not_satisfiable, :invalid_key], do: :reachable

  defp refusal(reason), do: {:unreachable, inspect(reason)}

  defp copy(item), do: if(Media.private_original?(item), do: :private, else: :public)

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
    job =
      Ingest.processing_job(item,
        source: "sweep",
        priority: 9,
        unique: [
          period: :infinity,
          keys: [:media_item_id],
          states: Oban.Job.unique_states(:incomplete)
        ]
      )

    case job && Derivation.attempt_with_job(item, job, org_id) do
      # Its type was changed to one with nothing to derive.
      nil ->
        Derivation.finish(item, %{}, org_id)
        false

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

  # `authorize_with: :error`: a refused read must fail the sweep, not report
  # that nothing is waiting.
  defp read_opts(org_id, query),
    do: [actor: Media.system(), tenant: org_id, authorize_with: :error, query: query]
end
