defmodule KilnCMS.Webhooks.UrlBackfill do
  @moduledoc """
  Clears the webhook URLs still stored in plaintext (#2794).

  The expand step of expand/contract: this release added
  `webhook_endpoints.url_encrypted`, and its migration filled it from
  `webhook_endpoints.url` but left the plaintext, which nodes of the previous
  release still read. This release writes only the encrypted column and clears
  the plaintext whenever a URL is saved. This pass empties the rest. A later
  release drops the column.

  ## What it does

    * An endpoint with a plaintext URL has it encrypted into its column, over
      what is there, and the plaintext set to `NULL`, in one `UPDATE`. The
      plaintext is never older than the ciphertext
      (`KilnCMS.CMS.WebhookEndpoint.url/1`).
    * A delivery row that still holds a full URL (`endpoint_url`, and a test
      ping's payload) has it masked, by `KilnCMS.Webhooks.display_url/1`. The
      migration masked the rows there were; nodes of the previous release may
      have written more since.

  It goes to the tables through Ecto rather than an Ash action, as
  `KilnCMS.Accounts.TotpSecretBackfill` does: it changes how a value is stored,
  so no change, notifier or `updated_at` should see it.

  ## When it runs

  `KilnCMS.Application` enqueues it on boot, ten minutes out, so a rolling
  deploy is normally over first: once it has run, a node of the previous release
  finds no URL to deliver to. A second pass follows a day later, for ledger rows
  a node that was slow to go wrote after the first. Deduplicated for a day at
  the database level; a run with nothing to do writes nothing. `config
  :kiln_cms, :webhook_url_backfill_on_boot, false` turns the boot enqueue off
  (the test and e2e builds do); `run/0` runs it by hand:

      bin/kiln_cms rpc 'IO.inspect(KilnCMS.Webhooks.UrlBackfill.run())'

  ## Rolling back past this release

  The previous release reads only the plaintext column. `revert/0` writes each
  URL back to it, leaves the encrypted copy, and takes this worker's jobs out of
  the queue:

      bin/kiln_cms rpc 'IO.inspect(KilnCMS.Webhooks.UrlBackfill.revert())'

  Run it on a node of this release as the last thing before switching the image.
  A node of this release that boots, or saves an endpoint's URL, after it clears
  plaintext again. The delivery ledger stays masked: those URLs are gone, and no
  release needs them to deliver.
  """
  use Oban.Worker,
    queue: :default,
    # A node of the previous release may claim the job and fail it, not knowing
    # this module. Five minutes apart (`backoff/1`), these outlast a slow deploy.
    max_attempts: 20,
    unique: [
      period: 86_400,
      fields: [:worker, :args],
      states: [:scheduled, :available, :executing, :retryable, :suspended, :completed]
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias KilnCMS.Keys.Vault
  alias KilnCMS.Webhooks

  @batch 1_000
  @second_pass %{"pass" => 2}

  # Transaction-scoped: `run/1` and `revert/1` never interleave.
  @lock_key "kiln_cms:webhook_url_backfill"

  @typedoc "What a run changed, by row count."
  @type result :: %{encrypted: non_neg_integer(), ledger_masked: non_neg_integer()}

  @impl Oban.Worker
  def backoff(_job), do: 300

  @impl Oban.Worker
  def perform(%Oban.Job{id: id, args: args}) do
    case run(job_id: id) do
      :reverted ->
        Logger.info("Webhook URL backfill skipped: it was reverted while waiting")

      result ->
        log_result(result)
        if args == %{}, do: queue_second_pass(id)
    end

    :ok
  end

  defp log_result(%{encrypted: 0, ledger_masked: 0}), do: :ok
  defp log_result(result), do: Logger.info("Webhook URL backfill: #{inspect(result)}")

  @doc false
  # Under the lock and only while the job's row is there: `revert/1` may have run
  # while the ledger was being masked, and a pass queued after it would clear
  # what it wrote back.
  @spec queue_second_pass(integer(), module()) :: :ok
  def queue_second_pass(job_id, repo \\ KilnCMS.Repo) do
    {:ok, result} =
      repo.transaction(fn ->
        lock(repo)
        if reverted?(repo, job_id), do: :ok, else: insert(@second_pass, 86_400)
      end)

    result
  end

  @doc """
  Run the pass over every endpoint and delivery row. See the moduledoc.

  `:job_id` names the job it runs for: `:reverted` when `revert/1` has taken
  that job away since, and nothing is changed.
  """
  @spec run(keyword()) :: result() | :reverted
  def run(opts \\ []) do
    repo = Keyword.get(opts, :repo, KilnCMS.Repo)

    {:ok, encrypted} =
      repo.transaction(fn ->
        lock(repo)
        if reverted?(repo, opts[:job_id]), do: :reverted, else: encrypt_all(repo)
      end)

    if encrypted == :reverted,
      do: :reverted,
      else: %{encrypted: encrypted, ledger_masked: mask_after(repo, <<0::128>>, 0)}
  end

  # One transaction for the lot: endpoints are added by hand, so there are few.
  defp encrypt_all(repo) do
    rows =
      repo.all(
        from(e in "webhook_endpoints",
          where: not is_nil(e.url),
          order_by: e.id,
          lock: "FOR UPDATE",
          select: {e.id, e.url}
        ),
        log: false
      )

    for {id, url} <- rows do
      set(repo, id, url_encrypted: Vault.encrypt(url), url: nil)
    end

    length(rows)
  end

  defp set(repo, id, values) do
    {1, _} =
      repo.update_all(from(e in "webhook_endpoints", where: e.id == ^id), [set: values],
        log: false
      )

    :ok
  end

  # By keyset over `id`, a batch a statement. An update matches the values it
  # read, so a row changed meanwhile is left alone.
  @next_deliveries """
  SELECT id, endpoint_url,
         CASE WHEN event = 'ping' AND jsonb_typeof(payload) = 'object'
                   AND jsonb_typeof(payload->'endpoint_url') = 'string'
              THEN payload->>'endpoint_url' END
  FROM webhook_deliveries
  WHERE id > $1
  ORDER BY id LIMIT $2
  """

  @mask """
  UPDATE webhook_deliveries AS d
  SET endpoint_url = v.new_url,
      payload = CASE WHEN v.new_ping IS NULL THEN d.payload
                     ELSE jsonb_set(d.payload, '{endpoint_url}', to_jsonb(v.new_ping)) END
  FROM unnest($1::uuid[], $2::text[], $3::text[], $4::text[], $5::text[])
       AS v (id, old_url, new_url, old_ping, new_ping)
  WHERE d.id = v.id
    AND d.endpoint_url IS NOT DISTINCT FROM v.old_url
    AND (v.new_ping IS NULL OR d.payload->>'endpoint_url' = v.old_ping)
  """

  defp mask_after(repo, after_id, count) do
    # Both statements carry full URLs, so neither may reach the query log.
    query_opts = [log: false, timeout: :infinity]

    case repo.query!(@next_deliveries, [after_id, @batch], query_opts).rows do
      [] ->
        count

      rows ->
        changed =
          for [id, url, ping] <- rows,
              {masked_url, masked_ping} = {mask(url), mask(ping)},
              masked_url != url or masked_ping != ping,
              do: [id, url, masked_url, ping, masked_ping]

        masked =
          if changed == [],
            do: 0,
            else: repo.query!(@mask, Enum.zip_with(changed, & &1), query_opts).num_rows

        mask_after(repo, rows |> List.last() |> hd(), count + masked)
    end
  end

  defp mask(nil), do: nil
  defp mask(url), do: Webhooks.display_url(url)

  @doc """
  Copy every encrypted URL back to its plaintext column, for a rollback to a
  release that reads only that (see the moduledoc), and take this worker's jobs
  out of the queue. A plaintext URL already in place is kept, since it is the
  newer one. One whose ciphertext does not decrypt is left alone and counted
  under `:unreadable`.
  """
  @spec revert(keyword()) :: %{restored: non_neg_integer(), unreadable: non_neg_integer()}
  def revert(opts \\ []) do
    repo = Keyword.get(opts, :repo, KilnCMS.Repo)

    {:ok, result} =
      repo.transaction(fn ->
        lock(repo)
        # Finished ones too: one would keep the boot after a roll forward from
        # queueing a new pass, and the plaintext would stay.
        repo.delete_all(jobs(), oban_opts())

        from(e in "webhook_endpoints",
          where: is_nil(e.url) and not is_nil(e.url_encrypted),
          lock: "FOR UPDATE",
          select: {e.id, e.url_encrypted}
        )
        |> repo.all(log: false)
        |> Enum.reduce(%{restored: 0, unreadable: 0}, fn row, acc ->
          Map.update!(acc, restore(repo, row), &(&1 + 1))
        end)
      end)

    result
  end

  defp restore(repo, {id, encrypted}) do
    case Vault.decrypt(encrypted) do
      {:ok, url} ->
        set(repo, id, url: url)
        :restored

      {:error, :decrypt_failed} ->
        :unreadable
    end
  end

  defp lock(repo),
    do: repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [@lock_key])

  defp reverted?(_repo, nil), do: false

  defp reverted?(repo, job_id),
    do: not repo.exists?(from(j in jobs(), where: j.id == ^job_id), oban_opts())

  defp jobs do
    worker = inspect(__MODULE__)
    from(j in Oban.Job, where: j.worker == ^worker)
  end

  defp oban_opts,
    do: [prefix: :kiln_cms |> Application.get_env(Oban, []) |> Keyword.get(:prefix, "public")]

  @doc """
  Queue the pass ten minutes out, unless one is already queued or ran today.
  Never raises: a node must not fail to start because this could not be queued.
  """
  @spec enqueue() :: :ok
  def enqueue, do: insert(%{}, 600)

  defp insert(args, delay) do
    case args |> new(schedule_in: delay) |> Oban.insert() do
      {:ok, _job} -> :ok
      {:error, reason} -> log_failure(reason)
    end
  rescue
    error -> log_failure(error)
  end

  defp log_failure(reason) do
    Logger.warning("Webhook URL backfill not queued: #{inspect(reason)}")
    :ok
  end
end
