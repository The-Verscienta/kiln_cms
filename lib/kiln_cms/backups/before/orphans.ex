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

  ## What it does with one

    * **It started deleting** (its meta says `started`, stamped before the
      first delete, or one of its holds reached `:running`): nothing is
      undone. Its page hears `:failed` with `operation_failed: true` and
      `:killed_running`, unless a hold of it was swept `swept:killed`,
      whose sweep already said so.
    * **It didn't**: a form its request closed (`delete_form` with
      `was_active`) is opened again, **as the admin who asked**, through
      `Operations.reopen_form/3` and the form's own policies, only when
      all of these hold, and otherwise stays closed, with the reason in
      the log:
        * no other delete of that form is queued or running (it closed the
          form itself, or will delete it);
        * that admin still may (`OperationWorker.read_admin/2`: the
          account exists, isn't erased or held after a restore, and is an
          admin of the site by its effective tier);
        * the form still exists and is inactive;
        * it wasn't changed since the request: its `updated_at` is no later
          than the job's `inserted_at` and a minute (the request closes
          the form just before it queues the job). An admin who changed it
          since wins.

      Its page hears `:failed` with `operation_failed: false` and
      `:killed` (Empty trash too), so it stops waiting.

  A job's handling that raises or exits is logged (its id and the type
  only) and left for the next sweep; the others are still handled.
  """

  alias KilnCMS.Backups
  alias KilnCMS.Backups.Before
  alias KilnCMS.Backups.Before.{Operations, OperationWorker}
  alias KilnCMS.CMS

  require Logger

  # The request closes the form, then queues the job.
  @skew_s 60

  # The hold statuses that mean its operation started (or may have).
  @started [:running, :operation_failed, :succeeded, :released]

  @doc "One pass. Always `:ok`."
  @spec run() :: :ok
  def run do
    case Operations.unsettled_dead_jobs() do
      {:ok, jobs} ->
        Enum.each(jobs, &handle_alone/1)

      :error ->
        Logger.warning("Killed operation sweep skipped: couldn't read the jobs")
    end

    :ok
  end

  # A boundary, as the hold sweep's: one job's failure never stops the rest.
  defp handle_alone(job) do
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
    case holds(op.ref) do
      {:ok, holds} ->
        if started?(job, holds), do: started(job, op, holds), else: not_started(job, op)

      :error ->
        Logger.warning("Operation job #{job.id} not swept yet: couldn't read its holds")
    end
  end

  defp holds(ref) do
    case Backups.list_backup_operation_holds_for_operation(ref,
           actor: Backups.system(),
           authorize_with: :error
         ) do
      {:ok, holds} -> {:ok, holds}
      {:error, _error} -> :error
    end
  end

  defp started?(%Oban.Job{meta: meta}, holds) do
    meta["started"] == true or
      Enum.any?(holds, fn hold ->
        hold.status in @started or not is_nil(hold.operation_started_at)
      end)
  end

  defp started(job, op, holds) do
    unless Enum.any?(holds, &(&1.error == "swept:killed")) do
      failed(op, :killed_running, true)
    end

    Logger.warning(
      "#{op.operation} (job #{job.id}) was killed after it started deleting; nothing is undone"
    )

    swept(job)
  end

  defp not_started(job, op) do
    case reopen(job, op) do
      :retry ->
        :ok

      _done ->
        failed(op, :killed, false)
        swept(job)
    end
  end

  ## The reopen

  defp reopen(job, %{operation: :delete_form, args: %{"was_active" => true} = args} = op) do
    form_id = args["form_id"]

    cond do
      not is_binary(form_id) ->
        :done

      another_delete?(op.org_id, form_id) ->
        closed(job, form_id, "another delete of it is queued or running")

      true ->
        reopen_as(job, op, form_id, args["actor_id"])
    end
  end

  defp reopen(_job, _op), do: :done

  defp another_delete?(org_id, form_id) do
    Enum.any?(Operations.in_flight(org_id), &(&1.form_id == form_id))
  end

  defp reopen_as(job, op, form_id, actor_id) when is_binary(actor_id) do
    case OperationWorker.read_admin(actor_id, op.org_id) do
      {:ok, actor, org} ->
        reopen_form(job, form_id, org, actor)

      {:refused, why} ->
        closed(job, form_id, "the admin who asked can't reopen it any more (#{why})")

      {:error, _reason} ->
        Logger.warning("Operation job #{job.id} not swept yet: couldn't read its admin")
        :retry
    end
  end

  defp reopen_as(job, _op, form_id, _actor_id), do: closed(job, form_id, "no admin recorded")

  defp reopen_form(job, form_id, org, actor) do
    opts = [actor: actor, tenant: org]

    case CMS.get_form(form_id, Keyword.put(opts, :not_found_error?, false)) do
      {:ok, nil} ->
        :done

      {:ok, %{active: true}} ->
        :done

      {:ok, form} ->
        if changed_since?(form, job),
          do: closed(job, form_id, "it was changed after the delete was asked for"),
          else: reopened(job, form_id, Operations.reopen_form(form_id, org, actor))

      {:error, _error} ->
        Logger.warning("Operation job #{job.id} not swept yet: couldn't read its form")
        :retry
    end
  end

  defp changed_since?(%{updated_at: %DateTime{} = updated}, %Oban.Job{
         inserted_at: %DateTime{} = at
       }),
       do: DateTime.compare(updated, DateTime.add(at, @skew_s, :second)) == :gt

  # Unknown is changed: the form stays closed, which loses nothing.
  defp changed_since?(_form, _job), do: true

  defp reopened(job, form_id, :ok) do
    Logger.warning("Form #{form_id} reopened: its delete job #{job.id} was killed before it ran")
    :done
  end

  defp reopened(_job, _form_id, {:ok, :gone}), do: :done

  # A write that failed stays failed: it is logged once, not every sweep.
  defp reopened(job, form_id, {:error, error}),
    do: closed(job, form_id, "reopening it failed (#{inspect(error.__struct__)})")

  defp closed(job, form_id, why) do
    Logger.warning(
      "Form #{form_id} left closed after its delete job #{job.id} was killed: #{why}"
    )

    :done
  end

  ## The end

  defp failed(op, reason, operation_failed?) do
    Operations.broadcast(op.org_id, op.ref, op.operation, op.args["form_id"], %{
      status: :failed,
      reason: reason,
      message: Before.describe(reason),
      operation_failed: operation_failed?
    })
  end

  defp swept(job), do: Operations.mark_job(job.id, %{"settled" => "swept"})
end
