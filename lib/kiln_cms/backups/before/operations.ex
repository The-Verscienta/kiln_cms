defmodule KilnCMS.Backups.Before.Operations do
  @moduledoc """
  The editor operations that back up first (#2228 part 3): **Empty trash**
  and **deleting a form that has submissions**. The pages call `request/3`
  and `request/4`; the backup, its hold and the deletion happen in a job
  (`KilnCMS.Backups.Before.OperationWorker`), outside any transaction.

  ## What a request answers

    * `{:done, result}`: the operation ran now, in the caller. Either there
      was nothing to back up for (an empty trash, a form with no
      submissions), or backups aren't configured for it here
      (`KilnCMS.Backups.Before.skip_reason/1`: `BACKUP_ENABLED=false`,
      `BACKUP_BEFORE_EMPTY_TRASH=false`, `BACKUP_BEFORE_DELETE_FORM=false`),
      which is logged as a warning.
    * `{:queued, ref}`: the job is queued. Its progress is broadcast on
      `topic/1` of the site as `{:backup_operation, event}` (see
      `OperationWorker`). `ref` names the operation; its holds carry it as
      `operation_ref`.
    * `{:error, reason}`: refused, nothing changed. `:forbidden` (the actor
      may not run it here), `:busy` (#{3} operations are waiting for or
      running after a backup across the instance), `:in_flight` (the same
      operation is already queued for this site or this form),
      `{:enqueue, reason}`, or a deletion's own error on the immediate path.

  ## Who may

  An admin of the site by its effective tier
  (`KilnCMS.Accounts.Scoping.effective_tier/2`), as the purge and form
  policies decide; for a form, also the form's own `can_destroy_form?`. The
  job asks again when it starts and again before it claims the hold, and
  the deletion itself runs as that admin, through the resources' policies.

  ## What Empty trash deletes

  Every trashed record of the site's content types whose `archived_at` is no
  later than the request (`:cutoff`): those existed before the backup was
  taken, so the backup has them. A record trashed after the request stays in
  the trash. A record a reference field still links to with "Don't allow
  it" stays too, and is counted apart (`held`), as on the Trash page.
  """

  import Ash.Expr, only: [expr: 1]
  import Ecto.Query, only: [from: 2]

  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.Backups
  alias KilnCMS.Backups.Before
  alias KilnCMS.Backups.Before.OperationWorker
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.Errors.TargetStillConnected
  alias KilnCMS.Repo

  require Logger

  # Instance-wide: operations waiting for or running after a backup at once.
  @max_active 3

  @page_size 50

  # The Oban states of a job that hasn't ended.
  @active_states ~w(available scheduled executing retryable)

  @type operation :: :empty_trash | :delete_form
  @type trash_result :: %{
          purged: non_neg_integer(),
          skipped: non_neg_integer(),
          held: non_neg_integer()
        }
  @type request_result :: {:done, term()} | {:queued, String.t()} | {:error, term()}

  @doc "How many operations may wait for or run after a backup at once, instance-wide."
  @spec max_active() :: pos_integer()
  def max_active, do: @max_active

  @doc "The PubSub topic a site's operation progress is broadcast on."
  @spec topic(String.t()) :: String.t()
  def topic(org_id) when is_binary(org_id), do: "backup_operation:" <> org_id

  @doc "Subscribe the caller to `topic/1`."
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(org_id), do: Phoenix.PubSub.subscribe(KilnCMS.PubSub, topic(org_id))

  @doc """
  Empty `org`'s trash as `actor`: at once when there is nothing to back up
  for or backups aren't configured for it, else in a job after the backup.
  See the moduledoc.
  """
  @spec request(:empty_trash, struct(), struct()) :: request_result()
  def request(:empty_trash, org, actor) do
    cutoff = DateTime.utc_now()

    cond do
      not admin?(actor, org) ->
        {:error, :forbidden}

      not trash_items?(org, actor, cutoff) ->
        {:done, %{purged: 0, skipped: 0, held: 0}}

      reason = Before.skip_reason(:empty_trash) ->
        skipped(:empty_trash, reason)
        {:done, empty_trash(org, actor, cutoff)}

      true ->
        enqueue(:empty_trash, org, actor, %{cutoff: DateTime.to_iso8601(cutoff)})
    end
  end

  @doc """
  Delete `form` (read with its `submission_count`, or it is loaded) as
  `actor`: at once when it has no submissions or backups aren't configured
  for it, else in a job after the backup. See the moduledoc.
  """
  @spec request(:delete_form, struct(), struct(), struct()) :: request_result()
  def request(:delete_form, form, org, actor) do
    opts = [actor: actor, tenant: org]

    cond do
      not admin?(actor, org) or not CMS.can_destroy_form?(actor, form, tenant: org) ->
        {:error, :forbidden}

      submissions(form, opts) == 0 ->
        done(delete_form(form.id, org, actor))

      reason = Before.skip_reason(:delete_form) ->
        skipped(:delete_form, reason)
        done(delete_form(form.id, org, actor))

      true ->
        close_and_enqueue(form, org, actor, opts)
    end
  end

  # An active form keeps taking submissions while its backup is taken, and
  # deleting it deletes them all. So it stops taking them first; the job
  # opens it again if it isn't deleted (`was_active`).
  defp close_and_enqueue(form, org, actor, opts) do
    count = submissions(form, opts)
    was_active = form.active == true

    with :ok <- close(form, was_active, opts) do
      :delete_form
      |> enqueue(org, actor, %{form_id: form.id, detail: count, was_active: was_active})
      |> reopen_unless_queued(form.id, was_active, org, actor)
    end
  end

  defp reopen_unless_queued({:queued, _ref} = queued, _form_id, _was_active, _org, _actor),
    do: queued

  defp reopen_unless_queued(error, form_id, was_active, org, actor) do
    if was_active, do: reopen_form(form_id, org, actor)
    error
  end

  defp close(_form, false, _opts), do: :ok

  defp close(form, true, opts) do
    case CMS.update_form(form, %{active: false}, opts) do
      {:ok, _closed} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Make form `form_id` active again as `actor`, after a delete that didn't
  happen. `:ok`, `{:ok, :gone}` or `{:error, error}`.
  """
  @spec reopen_form(String.t(), struct(), struct()) :: :ok | {:ok, :gone} | {:error, term()}
  def reopen_form(form_id, org, actor) do
    opts = [actor: actor, tenant: org]

    case CMS.get_form(form_id, Keyword.put(opts, :not_found_error?, false)) do
      {:ok, nil} ->
        {:ok, :gone}

      {:ok, form} ->
        case CMS.update_form(form, %{active: true}, opts) do
          {:ok, _open} -> :ok
          {:error, error} -> {:error, error}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Whether form `form_id` has a submission stored after `since`, read as
  `actor`. Unreadable is yes: the backup is then taken again.
  """
  @spec submissions_since?(String.t(), DateTime.t(), struct(), struct()) :: boolean()
  def submissions_since?(form_id, %DateTime{} = since, org, actor) do
    query = [filter: expr(id == ^form_id and exists(submissions, inserted_at > ^since))]

    case CMS.list_forms(actor: actor, tenant: org, query: query) do
      {:ok, []} -> false
      _found_or_unreadable -> true
    end
  end

  defp done({:ok, result}), do: {:done, result}
  defp done({:error, _} = error), do: error

  defp skipped(operation, reason) do
    Logger.warning(
      "#{operation} went ahead without a backup: " <>
        Before.describe(skip_sentence(operation, reason))
    )
  end

  defp skip_sentence(operation, :operation_off), do: {:operation_off, operation}
  defp skip_sentence(_operation, reason), do: reason

  defp enqueue(operation, org, actor, extra) do
    cond do
      busy?() ->
        {:error, :busy}

      in_flight?(org.id, operation, extra[:form_id]) ->
        {:error, :in_flight}

      true ->
        ref = Ash.UUID.generate()

        args =
          Map.merge(
            # `marks`: its job stamps how it ended (`OperationWorker`), so the
            # sweep can tell a killed one (`reopen_orphans/0`, #3840).
            %{
              operation: Atom.to_string(operation),
              ref: ref,
              org_id: org.id,
              actor_id: actor.id,
              marks: true
            },
            extra
          )

        case Oban.insert(OperationWorker.new(args)) do
          {:ok, %Oban.Job{conflict?: true}} -> {:error, :in_flight}
          {:ok, _job} -> {:queued, ref}
          {:error, reason} -> {:error, {:enqueue, Backups.Before.Holds.kind(reason)}}
        end
    end
  end

  @doc """
  Whether the instance has `max_active/0` operations waiting for or running
  after a backup: their jobs that haven't ended, or the holds still on their
  way (`:waiting`, `:ready`, `:running`), whichever is more. A read that
  fails is busy.
  """
  @spec busy?() :: boolean()
  def busy? do
    with {:ok, jobs} <- count_active_jobs(nil),
         {:ok, holds} <- count_open_holds() do
      max(jobs, holds) >= @max_active
    else
      _unreadable -> true
    end
  end

  @doc false
  # The holds still on their way, instance-wide, or `:error`.
  @spec count_open_holds() :: {:ok, non_neg_integer()} | :error
  def count_open_holds do
    case Backups.list_open_backup_operation_holds(
           actor: Backups.system(),
           authorize_with: :error
         ) do
      {:ok, holds} -> {:ok, length(holds)}
      {:error, _} -> :error
    end
  end

  @doc """
  The operations of `org_id` whose jobs haven't ended, oldest first:
  `%{ref, operation, form_id}`. `[]` when they can't be read.
  """
  @spec in_flight(String.t()) :: [%{ref: String.t(), operation: operation(), form_id: term()}]
  def in_flight(org_id) when is_binary(org_id) do
    org_id
    |> active_jobs_query()
    |> Repo.all()
    |> Enum.flat_map(fn args ->
      case OperationWorker.operation(args["operation"]) do
        {:ok, operation} ->
          [%{ref: args["ref"], operation: operation, form_id: args["form_id"]}]

        :error ->
          []
      end
    end)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Couldn't read the operations in flight: #{inspect(error.__struct__)}")
      []
  end

  @typedoc "One operation waiting for or running after a backup, as `in_flight_all/0` lists it."
  @type in_flight_entry :: %{
          ref: String.t(),
          operation: operation(),
          org_id: String.t(),
          form_id: String.t() | nil,
          job_state: String.t(),
          inserted_at: DateTime.t() | nil,
          attempted_at: DateTime.t() | nil
        }

  @doc """
  Every operation of the instance whose job hasn't ended, oldest first, for
  the Backups page's "Waiting on a backup" (#3839): its ref (its holds'
  `operation_ref`), site, form, the job's Oban state, and when it was queued
  and started. A killed job (the same rule as `in_flight/1`) is not listed.
  `[]` when the jobs can't be read. The page reads the names and holds
  itself, as the platform admin.
  """
  @spec in_flight_all() :: [in_flight_entry()]
  def in_flight_all do
    from(j in active_jobs(nil),
      select: %{
        args: j.args,
        state: j.state,
        inserted_at: j.inserted_at,
        attempted_at: j.attempted_at
      }
    )
    |> Repo.all()
    |> Enum.flat_map(&in_flight_entry/1)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Couldn't read the operations in flight: #{inspect(error.__struct__)}")
      []
  end

  defp in_flight_entry(%{args: args} = job) do
    with {:ok, operation} <- OperationWorker.operation(args["operation"]),
         org_id when is_binary(org_id) <- args["org_id"],
         ref when is_binary(ref) <- args["ref"] do
      [
        %{
          ref: ref,
          operation: operation,
          org_id: org_id,
          form_id: args["form_id"],
          job_state: job.state,
          inserted_at: job.inserted_at,
          attempted_at: job.attempted_at
        }
      ]
    else
      _malformed -> []
    end
  end

  defp in_flight?(org_id, operation, form_id) do
    Enum.any?(in_flight(org_id), fn op ->
      op.operation == operation and (operation == :empty_trash or op.form_id == form_id)
    end)
  end

  defp count_active_jobs(org_id) do
    {:ok, org_id |> active_jobs_query() |> Repo.aggregate(:count)}
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> :error
  end

  defp active_jobs_query(org_id), do: from(j in active_jobs(org_id), select: j.args)

  defp active_jobs(org_id) do
    worker = inspect(OperationWorker)

    # An `executing` job past its own timeout was killed (a deploy, the
    # timeout itself) and only waits for `Oban.Lifeline`: not in flight.
    dead_before =
      DateTime.add(DateTime.utc_now(), -OperationWorker.timeout_ms(), :millisecond)

    query =
      from(j in Oban.Job,
        where: j.worker == ^worker and j.state in ^@active_states,
        where: j.state != "executing" or j.attempted_at >= ^dead_before,
        order_by: [asc: j.id]
      )

    case org_id do
      nil -> query
      org_id -> from(j in query, where: fragment("?->>'org_id'", j.args) == ^org_id)
    end
  end

  ## Killed jobs (#3840)

  # Past its timeout, a margin more: Oban's timer starts a moment after
  # `attempted_at`, so the process can outlive the in-flight rule briefly.
  @dead_margin_ms :timer.minutes(2)

  @doc """
  Whether an operation's job is over without its own end having run: it is
  `discarded` or `cancelled`, or still `executing` more than
  `OperationWorker.timeout_ms/0` (and 2 minutes) after it started, which
  Oban only does for a job whose process was killed (a deploy, the timeout
  itself). `in_flight/1` stops counting it at the timeout.
  """
  @spec dead?(%{
          optional(:attempted_at) => DateTime.t() | nil,
          required(:state) => String.t(),
          optional(atom()) => term()
        }) :: boolean()
  def dead?(%{state: state}) when state in ["discarded", "cancelled"], do: true

  def dead?(%{state: "executing", attempted_at: %DateTime{} = at}),
    do: DateTime.compare(at, dead_before()) == :lt

  def dead?(_job), do: false

  defp dead_before do
    DateTime.add(
      DateTime.utc_now(),
      -(OperationWorker.timeout_ms() + @dead_margin_ms),
      :millisecond
    )
  end

  @doc """
  The dead jobs (`dead?/1`) whose own end never ran and that no sweep has
  handled: queued by this release (`marks`), with no `settled` in their
  meta. Oldest first, at most `limit`.
  """
  @spec unsettled_dead_jobs(pos_integer()) :: {:ok, [Oban.Job.t()]} | :error
  def unsettled_dead_jobs(limit \\ 100) do
    worker = inspect(OperationWorker)

    query =
      from(j in Oban.Job,
        where: j.worker == ^worker and j.queue == "backup_operations",
        where: fragment("? @> ?", j.args, ^%{"marks" => true}),
        where: fragment("?->'settled' IS NULL", j.meta),
        where:
          j.state in ["discarded", "cancelled"] or
            (j.state == "executing" and j.attempted_at < ^dead_before()),
        order_by: [asc: j.id],
        limit: ^limit
      )

    {:ok, Repo.all(query)}
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> :error
  end

  @doc """
  The job of the operation `ref`, `{:ok, nil}` when there is none (it was
  pruned), or `:error`. Through the `args` GIN index.
  """
  @spec job_for_ref(String.t()) :: {:ok, Oban.Job.t() | nil} | :error
  def job_for_ref(ref) when is_binary(ref) do
    worker = inspect(OperationWorker)

    query =
      from(j in Oban.Job,
        where: j.worker == ^worker and j.queue == "backup_operations",
        where: fragment("? @> ?", j.args, ^%{"ref" => ref}),
        order_by: [desc: j.id],
        limit: 1
      )

    {:ok, Repo.one(query)}
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> :error
  end

  @doc """
  Merge `meta` into job `job_id`'s meta (`settled`, `started`). `:ok`, or
  `:error` when the write failed (logged; never raises). A job with no id
  (built, not stored) is left alone: `:ok`.
  """
  @spec mark_job(term(), map()) :: :ok | :error
  def mark_job(job_id, meta) when is_integer(job_id) and is_map(meta) do
    Repo.update_all(
      from(j in Oban.Job,
        where: j.id == ^job_id,
        update: [set: [meta: fragment("? || ?", j.meta, type(^meta, :map))]]
      ),
      []
    )

    :ok
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning(
        "Operation job #{job_id}: couldn't record #{inspect(Map.keys(meta))} " <>
          "(#{inspect(error.__struct__)})"
      )

      :error
  end

  def mark_job(_job_id, _meta), do: :ok

  @doc """
  Broadcast `event` (a map with `:status`) about operation `ref` on `org_id`'s
  `topic/1`, in `OperationWorker`'s shape. Nothing for a site that is gone.
  """
  @spec broadcast(term(), String.t(), operation(), term(), map()) :: :ok
  def broadcast(org_id, ref, operation, form_id, event) when is_binary(org_id) do
    Phoenix.PubSub.broadcast(
      KilnCMS.PubSub,
      topic(org_id),
      {:backup_operation, Map.merge(event, %{ref: ref, operation: operation, form_id: form_id})}
    )
  end

  def broadcast(_org_id, _ref, _operation, _form_id, _event), do: :ok

  @doc """
  Reopen the forms whose delete job was killed before it deleted, and say
  so on their sites' pages (#3840): `KilnCMS.Backups.Before.Orphans.run/0`,
  run by `KilnCMS.Backups.OperationHoldSweepWorker`.
  """
  @spec reopen_orphans() :: :ok
  defdelegate reopen_orphans, to: KilnCMS.Backups.Before.Orphans, as: :run

  @doc false
  # Whether `actor` is an admin of `org` by its effective tier.
  @spec admin?(term(), term()) :: boolean()
  def admin?(%{id: _} = actor, %{id: org_id}), do: Scoping.effective_tier(actor, org_id) == :admin
  def admin?(_actor, _org), do: false

  defp submissions(%{submission_count: count}, _opts) when is_integer(count), do: count

  defp submissions(form, opts) do
    case Ash.load(form, [:submission_count], opts) do
      {:ok, %{submission_count: count}} when is_integer(count) -> count
      # Unknown counts as some: the backup is taken rather than skipped.
      _unreadable -> 1
    end
  end

  ## The deletions, shared by the immediate path and the job

  defp trash_items?(org, actor, cutoff) do
    Enum.any?(ContentTypes.all_for_org(org.id), fn ct ->
      query = [filter: expr(archived_at <= ^cutoff), select: [:id], limit: 1]
      ContentTypes.list_trashed!(ct, actor: actor, tenant: org, query: query) != []
    end)
  end

  @doc """
  Permanently delete every trashed record of `org` archived no later than
  `cutoff`, as `actor`, each type in batches of #{50}, oldest first behind an
  `archived_at` cursor, so a record whose purge fails is never fetched twice.
  Full rows: a row someone purged meanwhile comes back as a `StaleRecord`
  (#2531), which counts as neither purged nor skipped.
  """
  @spec empty_trash(struct(), struct(), DateTime.t()) :: trash_result()
  def empty_trash(org, actor, %DateTime{} = cutoff) do
    {purged, skipped, held} =
      Enum.reduce(ContentTypes.all_for_org(org.id), {0, 0, 0}, fn ct, acc ->
        purge_all(ct, actor, org, cutoff, acc, nil)
      end)

    %{purged: purged, skipped: skipped, held: held}
  end

  defp purge_all(ct, actor, org, cutoff, totals, cursor) do
    query =
      [{:filter, expr(archived_at <= ^cutoff)}] ++
        if(cursor, do: [{:filter, expr(archived_at > ^cursor)}], else: []) ++
        [sort: [archived_at: :asc], limit: @page_size]

    batch = ContentTypes.list_trashed!(ct, actor: actor, tenant: org, query: query)

    totals =
      Enum.reduce(batch, totals, fn record, acc ->
        ct |> ContentTypes.purge(record, actor: actor, tenant: org) |> tally(acc)
      end)

    case batch do
      [] -> totals
      _ when length(batch) < @page_size -> totals
      _ -> purge_all(ct, actor, org, cutoff, totals, List.last(batch).archived_at)
    end
  end

  defp tally(:ok, {ok, skipped, held}), do: {ok + 1, skipped, held}

  defp tally({:error, error}, {ok, skipped, held}) do
    cond do
      stale?(error) -> {ok, skipped, held}
      still_connected?(error) -> {ok, skipped, held + 1}
      true -> {ok, skipped + 1, held}
    end
  end

  defp tally(_other, {ok, skipped, held}), do: {ok, skipped + 1, held}

  defp stale?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%StaleRecord{}, &1))

  defp stale?(_error), do: false

  defp still_connected?(%TargetStillConnected{}), do: true

  defp still_connected?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &still_connected?/1)

  defp still_connected?(_error), do: false

  @doc """
  Delete form `form_id` of `org` as `actor`: `{:ok, :deleted}`, `{:ok, :gone}`
  when it no longer exists, or `{:error, error}`.
  """
  @spec delete_form(String.t(), struct(), struct()) :: {:ok, :deleted | :gone} | {:error, term()}
  def delete_form(form_id, org, actor) do
    opts = [actor: actor, tenant: org]

    case CMS.get_form(form_id, Keyword.put(opts, :not_found_error?, false)) do
      {:ok, nil} ->
        {:ok, :gone}

      {:ok, form} ->
        case CMS.destroy_form(form, opts) do
          :ok -> {:ok, :deleted}
          {:error, error} -> {:error, error}
        end

      {:error, error} ->
        {:error, error}
    end
  end
end
