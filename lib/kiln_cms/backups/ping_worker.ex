defmodule KilnCMS.Backups.PingWorker do
  @moduledoc """
  Pings a backup schedule's dead-man's-switch URL after a run it served
  (#2229, part B): the URL itself after a success, `<url>/fail` (the
  healthchecks.io convention) after a failure or a partly off-site success.

  Enqueued by the run's terminal write, in its transaction
  (`KilnCMS.Backups.Run.Changes.EnqueuePings`, which decides the kind). The
  job carries the schedule's id, the run's id, the kind and the run's
  `finished_at`, never the URL (the URL is the credential, ADR 0028). When it
  runs it reads both rows back as `KilnCMS.Backups.system/0` with
  `authorize_with: :error` (a refused read retries; it is never "gone") and
  sends nothing when:

    * the schedule is gone or has no URL now;
    * the run is gone, or did not run for this schedule;
    * the run did not cover every component the schedule backs up now (a
      schedule with media run on a node without a media directory): neither
      a success nor a `/fail` would be true of the schedule;
    * a success ping's run no longer has that outcome (`finished_at` is not
      the job's, or it is no longer a fully off-site success that never
      failed).

  ## The claim

  Just before the request, the job claims the check for its run: a
  `:record_ping` that writes only `last_ping_run_finished_at`, guarded in its
  UPDATE to a schedule whose last recorded run finished no later than this
  job's (`claim/2`). A job whose claim matches no row (a newer run's ping
  has claimed or recorded since, or the URL was cleared) sends nothing, so a
  late `/fail` never goes out after a newer success. A retry of the same
  job claims again. Two requests can still overlap when the newer job claims
  while the older one's request is already in flight; the older one's
  record is then refused by the same guard.

  ## The request

  `KilnCMS.SafeFetch.get/2`: the address is checked (`KilnCMS.Webhooks.SafeUrl`)
  and pinned on every call, so a name that resolves to a private address by
  now is refused, not dialled (ADR 0069), and no redirect is followed. The
  answer's body is capped at #{1024} bytes and cut there (`truncate_body`),
  and never read: the status alone decides. 5 s to connect and 5 s for the
  answer, on the `:webhooks` queue, which has the outbound HTTP to hosts an
  admin chose and the same SSRF posture.

  ## What is recorded

  `Backups.record_backup_schedule_ping/3` (`:record_ping`) writes, on a 2xx,
  `last_ping_at` and `last_ping_kind` and clears `last_ping_error`; on
  anything else `last_ping_error`, one of Kiln's own sentences ("answered
  HTTP 404", "timed out", "refused: …"). It is guarded by the run's
  `finished_at`, so a late job never records over a newer run's ping. A
  failure is logged at warning with the masked URL only
  (`KilnCMS.Webhooks.display_url/1`); the answer is neither stored nor
  logged.

  A transient failure (a timeout, a connection failure, a 5xx, a name that
  didn't resolve) returns a fixed atom (`:timeout`, `:transport`, `:dns`,
  `:http_5xx`) so Oban retries; a job's error never holds SafeFetch's text.
  A refusal, a redirect or a 4xx is recorded and ends the job. The backup
  itself is never touched.

  ## Rolling deploys

  Five attempts: a node from the release before has no such worker and
  fails the job, which a newer node then runs.
  """
  use Oban.Worker, queue: :webhooks, max_attempts: 5

  require Logger

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Run, Schedule}
  alias KilnCMS.SafeFetch
  alias KilnCMS.Webhooks

  @kinds ~w(success fail)
  @max_bytes 1024
  @connect_timeout 5_000
  @receive_timeout 5_000

  @doc """
  One job per schedule `run` served, pinging `kind` (`"success"` or
  `"fail"`). Ids only, and the run's `finished_at`.
  """
  @spec jobs(Run.t(), String.t()) :: [Oban.Job.changeset()]
  def jobs(%Run{schedule_ids: ids} = run, kind) when kind in @kinds do
    for id <- Enum.uniq(ids) do
      new(%{
        "schedule_id" => id,
        "run_id" => run.id,
        "kind" => kind,
        "finished_at" => iso(run.finished_at)
      })
    end
  end

  @doc """
  The URL a `kind` ping requests: `url` for a success, `url` with `/fail`
  appended to its path for a failure (`/x` becomes `/x/fail`, the query
  kept).
  """
  @spec ping_url(String.t(), String.t()) :: String.t()
  def ping_url(url, "success"), do: url

  def ping_url(url, "fail") do
    uri = URI.parse(url)
    path = String.trim_trailing(uri.path || "", "/")
    URI.to_string(%{uri | path: path <> "/fail"})
  end

  @impl Oban.Worker
  def perform(
        %Oban.Job{
          args: %{"schedule_id" => schedule_id, "run_id" => run_id, "kind" => kind} = args
        } = job
      )
      when is_binary(schedule_id) and is_binary(run_id) and kind in @kinds do
    finished_at = parse_time(args["finished_at"])

    with {:ok, schedule} <- read_schedule(schedule_id),
         {:ok, run} <- read_run(run_id),
         finished_at = finished_at || run.finished_at,
         :ok <- pingable(schedule, run, kind, finished_at),
         :ok <- claim(schedule, finished_at) do
      ping(schedule, kind, finished_at, job)
    else
      {:skip, reason} ->
        Logger.debug("Backup ping job #{job.id}: nothing sent (#{reason})")
        :ok

      {:error, _reason} = error ->
        error
    end
  end

  def perform(%Oban.Job{id: id}) do
    Logger.info("Backup ping job #{id}: no schedule, run or kind in the job, nothing sent")
    :ok
  end

  defp read_schedule(id) do
    case Backups.get_backup_schedule(id, actor: Backups.system(), authorize_with: :error) do
      {:ok, %Schedule{ping_url: url} = schedule} when is_binary(url) -> {:ok, schedule}
      {:ok, %Schedule{}} -> {:skip, :no_url}
      {:ok, nil} -> {:skip, :schedule_gone}
      {:error, _error} -> {:error, :unreadable}
    end
  end

  defp read_run(id) do
    case Backups.get_run(id,
           actor: Backups.system(),
           authorize_with: :error,
           not_found_error?: false
         ) do
      {:ok, %Run{} = run} -> {:ok, run}
      {:ok, nil} -> {:skip, :run_gone}
      {:error, _error} -> {:error, :unreadable}
    end
  end

  defp pingable(schedule, run, kind, finished_at) do
    cond do
      schedule.id not in run.schedule_ids -> {:skip, :not_this_schedule}
      not covered?(schedule, run) -> {:skip, :narrowed}
      kind == "success" and not still_success?(run, finished_at) -> {:skip, :no_longer_success}
      true -> :ok
    end
  end

  # Every component the schedule backs up, in what the run backed up. A
  # component a newer release wrote (`UnknownAtom`) is never covered.
  defp covered?(%Schedule{components: components}, %Run{components: done})
       when is_list(components),
       do: Enum.all?(components, &(&1 in done))

  defp covered?(_schedule, _run), do: false

  defp still_success?(run, finished_at) do
    run.status == :succeeded and run.offsite_status in [:complete, :none] and
      is_nil(run.last_failed_at) and same_time?(run.finished_at, finished_at)
  end

  defp same_time?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq
  defp same_time?(_a, nil), do: true
  defp same_time?(_a, _b), do: false

  defp ping(schedule, kind, finished_at, job) do
    url = ping_url(schedule.ping_url, kind)

    result =
      SafeFetch.get(url,
        max_bytes: @max_bytes,
        truncate_body: true,
        connect_timeout: @connect_timeout,
        receive_timeout: @receive_timeout,
        req_options: req_options()
      )

    case classify(result) do
      :ok ->
        record(schedule, finished_at, %{
          last_ping_at: DateTime.utc_now(),
          last_ping_kind: kind_atom(kind),
          last_ping_error: nil
        })

        event(:sent, schedule, kind)
        :ok

      {outcome, sentence, reason} ->
        Logger.warning(
          "Backup ping (#{kind}) of schedule #{schedule.id} to " <>
            "#{Webhooks.display_url(url)} failed (attempt #{job.attempt}): #{sentence}"
        )

        record(schedule, finished_at, %{last_ping_error: sentence})
        event(:failed, schedule, kind, reason)
        if outcome == :retry, do: {:error, reason}, else: :ok
    end
  end

  # `:ok`, or `{:retry | :final, sentence, reason}`: the sentence is Kiln's
  # own and what `last_ping_error` holds, the reason a fixed atom. The answer
  # is never read.
  defp classify({:ok, %{status: status}}) when status in 200..299, do: :ok

  defp classify({:ok, %{status: status}}) when status in 300..399,
    do: {:final, "answered with a redirect (HTTP #{status}), which isn't followed", :redirect}

  defp classify({:ok, %{status: status}}) when status in 500..599,
    do: {:retry, "answered HTTP #{status}", :http_5xx}

  defp classify({:ok, %{status: status}}) when is_integer(status),
    do: {:final, "answered HTTP #{status}", :http_4xx}

  defp classify({:error, "blocked URL: hostname resolution timed out"}),
    do: {:retry, "timed out resolving the host name", :timeout}

  defp classify({:error, "blocked URL: hostname could not be resolved"}),
    do: {:retry, "the host name could not be resolved", :dns}

  # `SafeUrl`'s reasons are a fixed set of phrases naming no URL.
  defp classify({:error, "blocked URL: " <> reason}),
    do: {:final, "refused: the URL #{reason}", :refused}

  defp classify({:error, "request failed: " <> detail}) do
    if String.contains?(detail, "timeout"),
      do: {:retry, "timed out", :timeout},
      else: {:retry, "couldn't connect", :transport}
  end

  defp classify(_other), do: {:retry, "couldn't connect", :transport}

  # The check, for this job's run (see "The claim"): `:ok`, `{:skip,
  # :superseded}` when the guard matches no row, `{:error, :unrecordable}`
  # otherwise (retried: nothing was sent).
  defp claim(schedule, finished_at) do
    case Backups.record_backup_schedule_ping(schedule, %{run_finished_at: finished_at},
           actor: Backups.system()
         ) do
      {:ok, _schedule} -> :ok
      {:error, error} -> if stale?(error), do: {:skip, :superseded}, else: {:error, :unrecordable}
    end
  end

  # A record that matches no row (a newer run's ping recorded first, the URL
  # cleared meanwhile) is done. Any other failure is logged: the ping went
  # out either way, and pinging again to record it is not worth a retry.
  defp record(schedule, finished_at, attrs) do
    case Backups.record_backup_schedule_ping(
           schedule,
           Map.put(attrs, :run_finished_at, finished_at),
           actor: Backups.system()
         ) do
      {:ok, _schedule} ->
        :ok

      {:error, error} ->
        if stale?(error),
          do: :ok,
          else: Logger.warning("Backup ping of schedule #{schedule.id} not recorded")
    end
  end

  defp stale?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))

  defp stale?(_error), do: false

  defp event(outcome, schedule, kind, reason \\ nil) do
    :telemetry.execute([:kiln_cms, :backups, :ping, outcome], %{count: 1}, %{
      schedule_id: schedule.id,
      kind: kind,
      reason: reason
    })
  end

  @doc false
  # `config :kiln_cms, KilnCMS.Backups.PingWorker, req_options: [...]`: the
  # test env's `Req.Test` stub. Applied last by `SafeFetch`.
  @spec req_options() :: keyword()
  def req_options,
    do: Keyword.get(Application.get_env(:kiln_cms, __MODULE__, []), :req_options, [])

  defp kind_atom("success"), do: :success
  defp kind_atom("fail"), do: :fail

  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso(_none), do: nil

  defp parse_time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _invalid -> nil
    end
  end

  defp parse_time(_none), do: nil
end
