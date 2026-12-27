defmodule KilnCMS.Backups.Before.Orphans do
  @moduledoc """
  The editor operations whose job was killed before its own end ran (#3840):
  a deploy, or the job's time limit, while it waited for its backup or
  deleted. `KilnCMS.Backups.OperationHoldSweepWorker` runs `run/0` after
  its hold sweep, every 5 minutes.

  ## Which jobs

  An `OperationWorker` job queued by this release (`args.marks`) that is
  over (`KilnCMS.Backups.Before.Operations.dead?/1`: `discarded`,
  `cancelled`, or `executing` past its timeout and 2 minutes) and whose
  meta has no `settled`. The job stamps `settled` as its first act when it
  ends, so such a job is one whose end never ran: nobody reopened its form
  or told its page. Each is handled once: the sweep stamps it
  `settled: "swept"`. A read that fails leaves it for the next sweep.

  A pass goes through all of them by id, a page at a time, for at most a
  minute, so jobs that keep being left for the next sweep never keep a
  newer one from its turn (#3852). A pass that runs out of time records the
  last id it handled in its own job's meta (`orphans_after`), whichever
  node ran it; the next one starts after it, and wraps round to the start.

  ## What it does with one

    * **It started deleting** (its meta says `started`, stamped before the
      first delete, or one of its holds reached `:running`): nothing is
      undone. Its page hears `:failed` with `operation_failed: true`,
      `:killed_running` and whether a backup is held for it (`backup_held`), unless a hold of it was swept `swept:killed`,
      whose sweep already said so.
    * **It didn't**: a form its request closed (`delete_form` with
      `was_active`) is opened again, **as the admin who asked**, through
      `Operations.reopen_form/4` and the form's own policies, only when
      all of these hold, and otherwise stays closed, with the reason in
      the log:
        * no other delete of that form is queued or running (it will delete
          it, and carries this job's `was_active` on, so it opens the form
          again if it doesn't). Asked under the form's lock, which a delete
          request takes too. When the jobs can't be read, the form isn't
          opened, and the next sweep tries again;
        * that admin still may (`OperationWorker.read_admin/2`: the
          account exists, isn't erased or held after a restore, and is an
          admin of the site by its effective tier);
        * the form still exists and is inactive;
        * it wasn't changed since the request
          (`Operations.changed_since?/2`: its `updated_at` is no later than
          the job's `inserted_at` and a minute). An admin who changed it
          since wins.

      Its page hears `:failed` with `operation_failed: false` and
      `:killed` (Empty trash too), so it stops waiting. Not when the job's
      own end ran and only its reopen didn't get an answer (`told` in its
      meta): the page has heard why.

  A job's handling that raises or exits is logged (its id and the type
  only) and left for the next sweep; the others are still handled.
  """

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.Backups.{Before, OperationHold, OperationHoldSweepWorker}
  alias KilnCMS.Backups.Before.{Holds, Operations, OperationWorker}
  alias KilnCMS.Repo

  require Logger

  @page 100
  @budget_ms :timer.minutes(1)

  @doc """
  One pass. Always `:ok`. `job_id:` is the sweep's own job, whose meta
  records where the pass stopped; without one, the pass starts at the
  oldest job. For the tests, `budget_ms:` (a minute) and `page:` (100). At
  least one job is handled, whatever the budget.
  """
  @spec run(keyword()) :: :ok
  def run(opts \\ []) do
    job_id = opts[:job_id]
    from = resume_after(job_id)

    pass = %{
      page: Keyword.get(opts, :page, @page),
      deadline: System.monotonic_time(:millisecond) + Keyword.get(opts, :budget_ms, @budget_ms)
    }

    stopped = with :finished <- jobs_after(from, :end, pass), do: wrap_round(from, pass)

    record(job_id, stopped)
  end

  defp wrap_round(0, _pass), do: :finished
  defp wrap_round(from, pass), do: jobs_after(0, from, pass)

  # Handle the jobs after id `after_id`, up to `last` (an id, or `:end`):
  # `:finished`, or `{:stopped, id}`, the last one handled.
  defp jobs_after(after_id, last, pass) do
    case Operations.unsettled_dead_jobs(after_id, pass.page) do
      {:ok, jobs} ->
        case jobs |> Enum.filter(&(last == :end or &1.id <= last)) |> handle_page(pass) do
          {:stopped, id} -> {:stopped, id}
          {:handled, id} when length(jobs) == pass.page -> jobs_after(id, last, pass)
          _the_last_page -> :finished
        end

      :error ->
        Logger.warning("Killed operation sweep stopped: couldn't read the jobs")
        {:stopped, after_id}
    end
  end

  defp handle_page([], _pass), do: :none

  defp handle_page(jobs, pass) do
    Enum.reduce_while(jobs, :none, fn job, _last ->
      sweep_job(job)

      if System.monotonic_time(:millisecond) >= pass.deadline,
        do: {:halt, {:stopped, job.id}},
        else: {:cont, {:handled, job.id}}
    end)
  end

  # Where the last pass that recorded it stopped, else 0. Unreadable is 0:
  # nothing is skipped, since a pass wraps round.
  defp resume_after(job_id) when is_integer(job_id) do
    worker = inspect(OperationHoldSweepWorker)

    query =
      from(j in Oban.Job,
        where: j.worker == ^worker and j.id < ^job_id,
        where: fragment("?->'orphans_after' IS NOT NULL", j.meta),
        order_by: [desc: j.id],
        limit: 1,
        select: j.meta
      )

    case Repo.one(query) do
      %{"orphans_after" => id} when is_integer(id) and id >= 0 -> id
      _none -> 0
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> 0
  end

  defp resume_after(_job_id), do: 0

  defp record(job_id, stopped) do
    after_id =
      case stopped do
        {:stopped, id} -> id
        :finished -> 0
      end

    _recorded = Operations.mark_job(job_id, %{"orphans_after" => after_id})
    :ok
  end

  @doc false
  # One dead job. A boundary, as the hold sweep's: one job's failure never
  # stops the rest.
  def sweep_job(%Oban.Job{} = job) do
    handle(job)
  catch
    kind, reason ->
      Logger.error(
        "Operation job #{job.id} not swept: its sweep stopped (#{type(kind, reason)}). " <>
          "It is tried again at the next sweep"
      )
  end

  defp type(:error, reason), do: inspect(Exception.normalize(:error, reason).__struct__)
  defp type(exit_or_throw, _reason), do: Atom.to_string(exit_or_throw)

  defp handle(%Oban.Job{args: args} = job) do
    with {:ok, operation} <- OperationWorker.operation(args["operation"]),
         ref when is_binary(ref) <- args["ref"],
         org_id when is_binary(org_id) <- args["org_id"] do
      handle(job, %{operation: operation, ref: ref, org_id: org_id, args: args})
    else
      _malformed -> swept(job)
    end
  end

  defp handle(job, op) do
    case Operations.operation_holds(op.ref) do
      {:ok, holds} ->
        if Operations.started?(job, holds),
          do: started(job, op, holds),
          else: not_started(job, op)

      :error ->
        Logger.warning("Operation job #{job.id} not swept yet: couldn't read its holds")
    end
  end

  defp started(job, op, holds) do
    unless Enum.any?(holds, &(&1.error == "swept:killed")) do
      failed(op, :killed_running, true, Enum.any?(holds, &kept?/1))
    end

    Logger.warning(
      "#{op.operation} (job #{job.id}) was killed after it started deleting; nothing is undone"
    )

    swept(job)
  end

  # Kept until a platform admin releases it. Not a `:ready` one: its
  # operation never claimed it, and the sweep ends it.
  defp kept?(%OperationHold{status: :ready}), do: false
  defp kept?(%OperationHold{status: status}), do: OperationHold.holding?(status)

  defp not_started(job, op) do
    case reopen(job, op) do
      :retry ->
        :ok

      _done ->
        # `told`: its own end ran and said why, all but the reopen.
        unless job.meta["told"] == true, do: failed(op, :killed, false, false)
        swept(job)
    end
  end

  ## The reopen

  defp reopen(job, %{operation: :delete_form, args: %{"was_active" => true} = args} = op) do
    case args do
      %{"form_id" => form_id, "actor_id" => actor_id}
      when is_binary(form_id) and is_binary(actor_id) ->
        reopen_as(job, op, form_id, actor_id)

      %{"form_id" => form_id} when is_binary(form_id) ->
        closed(job, form_id, "no admin recorded")

      _no_form ->
        :done
    end
  end

  defp reopen(_job, _op), do: :done

  defp reopen_as(job, op, form_id, actor_id) do
    case OperationWorker.read_admin(actor_id, op.org_id) do
      {:ok, actor, org} ->
        reopened(
          job,
          form_id,
          Operations.reopen_form(form_id, org, actor, ref: op.ref, asked: job)
        )

      {:refused, why} ->
        closed(job, form_id, "the admin who asked can't reopen it any more (#{why})")

      {:error, _reason} ->
        Logger.warning("Operation job #{job.id} not swept yet: couldn't read its admin")
        :retry
    end
  end

  defp reopened(job, form_id, {:ok, :opened}) do
    Logger.warning("Form #{form_id} reopened: its delete job #{job.id} was killed before it ran")
    :done
  end

  defp reopened(_job, _form_id, {:ok, what}) when what in [:open, :gone], do: :done

  defp reopened(job, form_id, {:ok, :deleting}),
    do: closed(job, form_id, "another delete of it is queued or running")

  defp reopened(job, form_id, {:ok, :changed}),
    do: closed(job, form_id, "it was changed after the delete was asked for")

  defp reopened(job, _form_id, {:error, :unreadable}) do
    Logger.warning(
      "Operation job #{job.id} not swept yet: the database didn't let its form be looked at " <>
        "or opened"
    )

    :retry
  end

  # A write the form itself refused stays refused: it is logged once, not every sweep.
  defp reopened(job, form_id, {:error, error}),
    do: closed(job, form_id, "reopening it failed (#{Holds.kind(error)})")

  defp closed(job, form_id, why) do
    Logger.warning(
      "Form #{form_id} left closed after its delete job #{job.id} was killed: #{why}"
    )

    :done
  end

  ## The end

  defp failed(op, reason, operation_failed?, backup_held?) do
    Operations.broadcast(op.org_id, op.ref, op.operation, op.args["form_id"], %{
      status: :failed,
      reason: reason,
      message: Before.describe(reason),
      operation_failed: operation_failed?,
      backup_held: backup_held?
    })
  end

  defp swept(job), do: Operations.mark_job(job.id, %{"settled" => "swept"})
end
