defmodule KilnCMS.IndexNow.FlushWorker do
  @moduledoc """
  Sends one site's queued IndexNow URLs (`KilnCMS.CMS.IndexNowPending`) in one
  request (#2257), and records how it went on the site's
  `KilnCMS.CMS.SiteIndexNow` row.

  ## No retry storm

  One job per site at a time: unique on `org_id` while it is available,
  scheduled, running or retrying, so a burst of publishes, or publishes during
  an engine outage, never puts a second request for the same site in flight.
  It makes one attempt. A failure sets the site's backoff (`next_attempt_after`:
  the engine's `Retry-After` when it sends one, else 5 minutes doubling per
  consecutive failure, at most a day), and URLs it could not send stay queued.
  `KilnCMS.IndexNow.SweepWorker` comes back for them once the backoff passes;
  a job that finds the site still backing off sends nothing.

  ## What it sends

  At most `KilnCMS.IndexNow.max_urls/0` URLs, oldest first, as the protocol's
  JSON body (`host`, `key`, `keyLocation`, `urlList`) to
  `KilnCMS.IndexNow.endpoint/0`, through `KilnCMS.SafeFetch` (no redirects,
  bounded timeouts and body). Only URLs on the site's current host go: a site
  that moved to a custom domain since a URL was queued drops the old one, which
  the key file on the new host could not vouch for. URLs queued longer than
  `KilnCMS.IndexNow.stale_after_seconds/0` are dropped and counted.

  ## Outcomes

    * `200`/`202`: the sent rows are deleted (unless a newer publish re-queued
      one while the request was out) and the failure count resets.
    * `429`, `5xx`, a transport error: the rows stay; backoff.
    * `403` (key not verified): the rows stay; backoff. The engine may have
      read a key file a cache still held from before the key changed or
      IndexNow was turned on, so the same request can succeed later.
    * Any other `4xx` (`400` bad request, `422` URLs not on the key's host):
      sending the same request again cannot succeed, so the batch is dropped;
      backoff.
  """
  use Oban.Worker,
    queue: :webhooks,
    max_attempts: 1,
    # `period: :infinity`: Oban's default 60-second period would let a job
    # still waiting in a backed-up queue be joined by a second one.
    unique: [
      period: :infinity,
      keys: [:org_id],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  require Ash.Query
  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.IndexNow
  alias KilnCMS.SafeFetch

  @base_backoff_seconds 300
  @max_backoff_seconds 24 * 3600

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"org_id" => org_id}}) do
    started_at = DateTime.utc_now()

    with {:submit, true} <- {:submit, IndexNow.submit?()},
         {:org, %{} = org} <- {:org, organization(org_id)},
         {:settings, %{} = settings} <- {:settings, IndexNow.settings(org_id)},
         {:backoff, false} <- {:backoff, backing_off?(settings, started_at)} do
      flush(org, settings, started_at)
    else
      # The deployment stopped submitting after this job was queued (an
      # operator's KILN_INDEXNOW=false, a new KILN_ENV_LABEL): send nothing,
      # and keep the queue in case it comes back on.
      {:submit, false} -> :ok
      # Gone, or turned off: nothing will ever send these.
      {:org, nil} -> drop_all(org_id)
      {:settings, nil} -> drop_all(org_id)
      # The sweeper returns once the backoff has passed.
      {:backoff, true} -> :ok
    end
  end

  defp flush(org, settings, started_at) do
    base_url = KilnCMSWeb.Tenant.base_url(org)
    host = URI.parse(base_url).host
    dropped = drop_stale(org.id, started_at)

    {on_host, off_host} =
      org.id
      |> pending()
      |> Enum.split_with(&(URI.parse(&1.url).host == host))

    # URLs of a host the site no longer answers on: dropped, and counted.
    dropped = dropped + destroy(off_host, org.id)

    case on_host do
      [] ->
        if dropped > 0, do: record(settings, %{last_dropped_count: dropped})
        :ok

      rows ->
        rows
        |> submit(host, base_url, settings.key)
        |> settle(rows, settings, started_at, dropped)
    end
  end

  defp submit(rows, host, base_url, key) do
    body =
      Jason.encode!(%{
        host: host,
        key: key,
        keyLocation: base_url <> IndexNow.key_path(),
        urlList: Enum.map(rows, & &1.url)
      })

    IndexNow.endpoint()
    |> SafeFetch.post(body,
      headers: [{"content-type", "application/json; charset=utf-8"}],
      receive_timeout: 15_000,
      truncate_body: true,
      max_bytes: 16 * 1024,
      req_options: IndexNow.req_options()
    )
  end

  defp settle({:ok, %{status: status}}, rows, settings, started_at, dropped)
       when status in [200, 202] do
    # A row re-queued after this flush started stays for the next one: the
    # engine was told about the page before that later change. Decided in the
    # database, against the row as it is now, not as it was read.
    destroy_sent(rows, settings.org_id, started_at)

    record(settings, %{
      last_submitted_at: DateTime.utc_now(),
      last_outcome: :ok,
      last_http_status: status,
      last_error: nil,
      last_url_count: length(rows),
      last_dropped_count: dropped,
      consecutive_failures: 0,
      next_attempt_after: nil
    })

    :ok
  end

  defp settle({:ok, %{status: status} = response}, rows, settings, _started_at, dropped) do
    retry? = status in [403, 429] or status >= 500
    unless retry?, do: destroy(rows, settings.org_id)
    failed(settings, rows, dropped, status, status_message(status), retry_after(response))
  end

  defp settle({:error, reason}, rows, settings, _started_at, dropped) do
    # `SafeFetch`'s reason already says what failed.
    failed(settings, rows, dropped, nil, to_string(reason), nil)
  end

  defp failed(settings, rows, dropped, status, message, retry_after) do
    failures = settings.consecutive_failures + 1

    wait =
      retry_after ||
        min(@base_backoff_seconds * Integer.pow(2, failures - 1), @max_backoff_seconds)

    record(settings, %{
      last_submitted_at: DateTime.utc_now(),
      last_outcome: :failed,
      last_http_status: status,
      last_error: String.slice(message, 0, 500),
      last_url_count: length(rows),
      last_dropped_count: dropped,
      consecutive_failures: failures,
      next_attempt_after: DateTime.add(DateTime.utc_now(), wait, :second)
    })

    Logger.warning("IndexNow submission for org #{settings.org_id} failed: #{message}")
    # Recorded on the row for the settings page; the job itself is done, so
    # Oban does not retry it on top of the backoff.
    :ok
  end

  # The engine's answer for the status, never its body (whatever it sent is
  # not ours to show an admin verbatim).
  defp status_message(400), do: "HTTP 400: the engine refused the request as malformed."

  defp status_message(403),
    do: "HTTP 403: the engine could not verify the key. Check that /indexnow.txt is reachable."

  defp status_message(422),
    do: "HTTP 422: the engine says these URLs do not belong to the key's host."

  defp status_message(429), do: "HTTP 429: the engine asked us to slow down."
  defp status_message(status), do: "HTTP #{status} from the engine."

  # `Retry-After` in seconds, within (0, a day]. An HTTP date is not parsed;
  # the default backoff applies.
  defp retry_after(%{headers: headers}) when is_map(headers) do
    with [value | _] <- Map.get(headers, "retry-after"),
         {seconds, ""} when seconds > 0 <- Integer.parse(String.trim(value)) do
      min(seconds, @max_backoff_seconds)
    else
      _other -> nil
    end
  end

  defp retry_after(_response), do: nil

  defp backing_off?(%{next_attempt_after: %DateTime{} = at}, now),
    do: DateTime.compare(at, now) == :gt

  defp backing_off?(_settings, _now), do: false

  defp pending(org_id) do
    CMS.list_index_now_pending!(
      actor: IndexNow.system(),
      tenant: org_id,
      authorize_with: :error,
      query: [sort: [queued_at: :asc], limit: IndexNow.max_urls()]
    )
  end

  defp drop_stale(org_id, now) do
    cutoff = DateTime.add(now, -IndexNow.stale_after_seconds(), :second)

    [
      actor: IndexNow.system(),
      tenant: org_id,
      authorize_with: :error,
      query: [filter: [queued_at: [less_than: cutoff]]]
    ]
    |> CMS.list_index_now_pending!()
    |> destroy(org_id)
  end

  defp drop_all(org_id) do
    CMS.list_index_now_pending!(actor: IndexNow.system(), tenant: org_id, authorize_with: :error)
    |> destroy(org_id)

    :ok
  end

  defp destroy_sent(rows, org_id, started_at) do
    ids = Enum.map(rows, & &1.id)

    query =
      KilnCMS.CMS.IndexNowPending
      |> Ash.Query.filter(id in ^ids and queued_at <= ^started_at)

    %Ash.BulkResult{status: :success} =
      CMS.destroy_index_now_pending(query,
        actor: IndexNow.system(),
        tenant: org_id,
        bulk_options: [return_errors?: true]
      )
  end

  # Returns how many rows went.
  defp destroy([], _org_id), do: 0

  defp destroy(rows, org_id) do
    %Ash.BulkResult{status: :success} =
      CMS.destroy_index_now_pending(rows,
        actor: IndexNow.system(),
        tenant: org_id,
        bulk_options: [return_errors?: true]
      )

    length(rows)
  end

  defp record(settings, attrs) do
    CMS.record_index_now_submission!(settings, attrs,
      actor: IndexNow.system(),
      tenant: settings.org_id
    )
  end

  # The site the job was queued for, or nil when it no longer exists.
  defp organization(org_id) do
    # authorize?: false — a system read of the job's own site to build its
    # public host; only its slug and custom domain (the hostname) are used.
    case KilnCMS.Accounts.get_organization(org_id, authorize?: false) do
      {:ok, org} -> org
      _missing -> nil
    end
  end
end
