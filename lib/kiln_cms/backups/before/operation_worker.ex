defmodule KilnCMS.Backups.Before.OperationWorker do
  @moduledoc """
  The job of an editor operation that backs up first (#2228 part 3, ADR
  0099): Empty trash, or deleting a form that has submissions. Queued by
  `KilnCMS.Backups.Before.Operations.request/3,4`. Outside any transaction,
  it takes the backup, holds it, deletes, and settles the hold.

  ## What it does

  1. **Refuses a second attempt** and **a late start.** `max_attempts: 1`,
     and an attempt above 1 deletes nothing (`:retried`). Neither does an
     attempt that starts more than 10 minutes after the job was queued
     (`:expired`).
  2. **Asks again whether the admin may**, as the slug regeneration does:
     the account exists, isn't erased, isn't held after a restore, and is
     still an admin of the site by its effective tier. Otherwise it deletes
     nothing.
  3. **Takes the backup and holds it.** At most 3 backups per operation,
     counted from its holds (`operation_ref`), so the count is the
     database's. Each opens a hold (`KilnCMS.Backups.Before.start/2`, a
     recent backup reused per `BACKUP_BEFORE_<OP>_REUSE_MINUTES`) after the
     instance-wide check (`Operations.busy?/0`, holds still on their way).
     It then waits in this attempt, resolving every 2 seconds, for at most 2
     hours. A backup that failed is taken again while a try is left; a
     `.keep` that couldn't be made on it too, once that hold is refused.
  4. **Claims the hold** (`claim/2`) after asking about the admin again, and
     deletes as that admin, through the resources' policies. Success ends
     the hold (`succeed/1`). An error or a crash in the deletion keeps it
     (`fail/2`) until a platform admin releases it.

  When no hold could be had, a failed backup blocks the operation unless
  `BACKUP_BEFORE_ALLOW_FAILURE` names it (or is `all`): then it runs
  without one, with a warning. A hold that was `:ready` and is not going to
  be claimed (its claim was refused, the admin may not any more) is
  **refused** (`KilnCMS.Backups.Before.refuse/2`): it ends without a
  platform admin, keeping why. Only this job claims its holds, so a refused
  hold's operation never started.

  ## A job restored from a backup never deletes again

  The job asks for its backup itself, from its single attempt, while Oban
  has it `executing`. Every dump that has the hold therefore has the job
  `executing` with that attempt spent. Restoring one, `Oban.Lifeline`
  discards it (attempts spent) rather than running it again, and step 1
  refuses an attempt that runs anyway. A dump taken before the job started
  (it sat `available`) is caught by the 10 minutes: the job is fetched at
  once, since the request refuses while `Operations.busy?/0`. A reused
  backup is older than the job. A restored hold is never claimed: nothing
  but this job claims holds, and the sweeper abandons it an hour after it
  is `:ready`.

  ## A job that was killed (#3840)

  Every end stamps the job's meta `settled: true` once its own reopen and
  broadcast have run, and the deletion stamps `started: true` just before
  it deletes (`Operations.mark_job/2`); without a hold, a `started` that
  can't be written stops the deletion (`:not_recorded`). A job that is over without `settled` was
  killed (a deploy, its time limit) before its end could reopen its form
  or tell its page: `KilnCMS.Backups.Before.Orphans` does both, from the
  hold sweep, and `started` tells it never to undo anything.

  ## Progress

  Broadcast on `KilnCMS.Backups.Before.Operations.topic/1` of the site as
  `{:backup_operation, event}`, `event` a map with `:ref`, `:operation` and
  `:status`:

    * `:waiting`: a backup is being taken (`:attempt`, 1 to 3);
    * `:running`: the hold is claimed, and the deletion runs;
    * `:done`: `:result` (Empty trash: `%{purged, skipped, held}`; a form:
      `:deleted` or `:gone`), and `:unheld` with why when it ran without a
      held backup (`{:overridden, reason}` or `{:skipped, reason}`);
    * `:failed`: `:reason`, and `:message`, `Before.describe/1`'s sentence.
      Nothing was deleted, unless `:operation_failed` is true (the deletion
      itself failed part-way). `:backup_held` says whether a backup is held
      for it until a platform admin releases it: false when nothing was
      deleted, and when the deletion ran without a held backup (#3852).

  `config :kiln_cms, KilnCMS.Backups.Before.OperationWorker` takes, for the
  tests only, `poll_ms:` (2 000), `wait_ms:` (2 hours) and `on_wait:` (a
  zero-arity function called before each look, which drives a test's backup
  chain).
  """
  use Oban.Worker,
    queue: :backup_operations,
    max_attempts: 1,
    # One Empty trash per site, one delete per form, at a time: a second
    # request while one is queued is a conflict (`Operations` answers
    # `:in_flight`), never a second backup. One already executing is
    # `Operations`' own check, which also tells a killed job from a live one.
    unique: [
      keys: [:operation, :org_id, :form_id],
      states: [:available, :scheduled],
      period: :infinity
    ]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Before, OperationHold}
  alias KilnCMS.Backups.Before.{Holds, Operations}

  require Logger

  @operations %{"empty_trash" => :empty_trash, "delete_form" => :delete_form}

  @start_within_s 600
  @max_backups 3
  @default_poll_ms 2_000
  # All the backups of one operation share this wait.
  @default_wait_ms 2 * 60 * 60_000

  # Ran on backups' clocks, compared with this node's (ADR 0099's limit).
  @skew_s 60

  # The backup wait (2 h, all tries together), a claim's (15 min by
  # default) and the deletion: 30 min inside `Oban.Lifeline`'s 3 h, as
  # `oban_lifeline_test.exs` checks, so a live job is never rescued.
  @impl Oban.Worker
  def timeout(_job), do: timeout_ms()

  @doc false
  # Its `timeout/1` without a job, for `Operations`' in-flight read.
  def timeout_ms, do: :timer.minutes(150)

  @doc "An operation's name from a job's args, through this literal table."
  @spec operation(term()) :: {:ok, Operations.operation()} | :error
  def operation(name), do: Map.fetch(@operations, name)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args} = job) do
    with {:ok, operation} <- operation(args["operation"]),
         org_id when is_binary(org_id) <- args["org_id"],
         ref when is_binary(ref) <- args["ref"] do
      ctx = %{operation: operation, org_id: org_id, ref: ref, args: args, job_id: job.id}
      ctx |> run(job) |> settle(ctx)
    else
      _malformed -> {:cancel, :malformed}
    end
  end

  defp run(_ctx, %Oban.Job{attempt: attempt}) when attempt > 1, do: {:refused, :retried}

  defp run(ctx, job) do
    if expired?(job) do
      {:refused, :expired}
    else
      with {:ok, actor, org} <- admin(ctx) do
        backups(Map.merge(ctx, %{actor: actor, org: org, deadline: deadline()}), 1)
      end
    end
  end

  defp expired?(%Oban.Job{inserted_at: %DateTime{} = at}),
    do: DateTime.diff(DateTime.utc_now(), at) > @start_within_s

  defp expired?(_job), do: false

  ## The admin, asked again

  defp admin(%{args: args, org_id: org_id}) do
    case args["actor_id"] do
      nil -> {:refused, :no_actor}
      actor_id -> read_admin(actor_id, org_id)
    end
  end

  @doc false
  # The admin who asked, asked again: `{:ok, user, org}`, `{:refused, why}`
  # (no account, erased, held after a restore, not an admin of the site by
  # its effective tier, no site) or `{:error, reason}` when unreadable. Also
  # `KilnCMS.Backups.Before.Orphans`', before it reopens a form as them.
  @spec read_admin(String.t(), String.t()) ::
          {:ok, struct(), struct()} | {:refused, atom()} | {:error, term()}
  def read_admin(actor_id, org_id) do
    with {:ok, user} <- read_user(actor_id),
         :ok <- still_admin(user, org_id),
         {:ok, org} <- read_org(org_id) do
      {:ok, user, org}
    end
  end

  defp read_user(actor_id) do
    # authorize?: false — `User` reads are self-only; the id was stamped by the
    # admin who asked, and is read only to decide whether that admin still may.
    case Accounts.get_user(actor_id, authorize?: false, not_found_error?: false) do
      {:ok, nil} -> {:refused, :no_account}
      {:ok, %{anonymized_at: %DateTime{}}} -> {:refused, :erased}
      {:ok, user} -> {:ok, user}
      {:error, error} -> {:error, {:read_actor, error_tag(error)}}
    end
  end

  defp still_admin(user, org_id) do
    if RestoreHold.held?(user) do
      {:refused, :held}
    else
      case Scoping.fetch_tier(user, org_id) do
        {:ok, :admin} -> :ok
        {:ok, _not_admin} -> {:refused, :not_an_admin}
        # Not a refusal: the form it closed is left to the sweep to open.
        {:error, error} -> {:error, {:read_actor, error_tag(error)}}
      end
    end
  end

  defp read_org(org_id) do
    # authorize?: false — one organization by primary key, the one the admin
    # asked for, read to run the deletion in it as that admin.
    case Accounts.get_organization(org_id, authorize?: false, not_found_error?: false) do
      {:ok, nil} -> {:refused, :no_site}
      {:ok, org} -> {:ok, org}
      {:error, error} -> {:error, {:read_site, error_tag(error)}}
    end
  end

  ## The backups

  defp backups(ctx, attempt) do
    with :ok <- below_cap(ctx),
         :ok <- not_busy() do
      broadcast(ctx, %{status: :waiting, attempt: attempt})

      case Before.start(ctx.operation,
             org_id: ctx.org_id,
             detail: ctx.args["detail"],
             operation_ref: ctx.ref,
             reuse_minutes: Before.reuse_minutes(ctx.operation)
           ) do
        {:ok, %OperationHold{} = hold} -> await(ctx, hold, attempt, ctx.deadline)
        {:ok, {:skipped, reason}} -> unheld(ctx, {:skipped, reason})
        {:ok, {:overridden, reason}} -> unheld(ctx, {:overridden, reason})
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :too_many_backups} = error -> no_hold(ctx, error)
      other -> other
    end
  end

  # The holds this operation has had, saved: an attempt never takes a
  # fourth backup, whatever it remembers.
  defp below_cap(ctx) do
    case Backups.list_backup_operation_holds_for_operation(ctx.ref,
           actor: Backups.system(),
           authorize_with: :error
         ) do
      {:ok, holds} when length(holds) >= @max_backups -> {:error, :too_many_backups}
      {:ok, _holds} -> :ok
      {:error, error} -> {:error, {:read_holds, error_tag(error)}}
    end
  end

  defp not_busy do
    case Operations.count_open_holds() do
      {:ok, count} when is_integer(count) ->
        if(count < Operations.max_active(), do: :ok, else: {:error, :busy})

      :error ->
        {:error, :busy}
    end
  end

  defp await(ctx, %OperationHold{status: :waiting} = hold, attempt, deadline) do
    if System.monotonic_time(:millisecond) >= deadline do
      # The sweeper settles the hold once its backup ends.
      {:error, :backup_timeout}
    else
      config(:on_wait, fn -> :ok end).()
      Process.sleep(config(:poll_ms, @default_poll_ms))

      case Before.resolve(hold) do
        {:ok, hold} -> await(ctx, hold, attempt, deadline)
        # A read failed and nothing changed: look again.
        {:error, _reason} -> await(ctx, hold, attempt, deadline)
      end
    end
  end

  defp await(ctx, %OperationHold{status: :ready} = hold, attempt, _deadline),
    do: claim(ctx, hold, attempt)

  defp await(ctx, %OperationHold{status: :backup_failed} = hold, attempt, _deadline) do
    if attempt < @max_backups,
      do: backups(ctx, attempt + 1),
      else: no_hold(ctx, {:error, {:backup_failed, hold.error}})
  end

  defp await(_ctx, %OperationHold{}, _attempt, _deadline), do: {:error, :not_ready}

  defp deadline,
    do: System.monotonic_time(:millisecond) + config(:wait_ms, @default_wait_ms)

  # No held backup: blocked, unless the override names the operation.
  defp no_hold(ctx, {:error, reason} = error) do
    case Before.settle(ctx.operation, error) do
      {:ok, {:overridden, reason}} -> unheld(ctx, {:overridden, reason})
      {:error, ^reason} -> error
    end
  end

  ## The claim and the deletion

  defp claim(ctx, hold, attempt) do
    case admin(ctx) do
      {:ok, actor, org} ->
        claim_as(%{ctx | actor: actor, org: org}, hold, attempt)

      {:refused, why} = refused ->
        refuse(hold, why)
        refused

      {:error, reason} = error ->
        # The admin couldn't be read: nothing will claim this hold.
        refuse(hold, reason)
        error
    end
  end

  defp claim_as(ctx, hold, attempt) do
    with {:ok, ctx} <- covered(ctx, hold),
         {:ok, running} <- Before.claim(hold) do
      held(ctx, running)
    else
      {:not_covered, reason} ->
        # Not a failed backup: the override never lets this through.
        refuse(hold, reason)
        if attempt < @max_backups, do: backups(ctx, attempt + 1), else: {:error, reason}

      {:error, reason} ->
        # The claim stopped before `:start_operation` committed, so the
        # operation hasn't started; a hold still `:ready` is refused.
        refuse(hold, reason)
        retry_claim(ctx, reason, attempt)
    end
  end

  # What a reused backup covers: it can predate the request. Its run started
  # at `started_at` (on the backup's clock, so a minute's margin): Empty
  # trash deletes nothing trashed after that, and a form whose submissions
  # arrived since is not covered, since deleting it deletes them all
  # (`on_delete: :delete`). Then another backup is taken.
  # A backup taken for this request started after it: the request's cutoff
  # stands, and the form was closed before the request queued the job.
  defp covered(ctx, %OperationHold{reused: reused}) when reused != true, do: {:ok, ctx}

  defp covered(ctx, hold) do
    case held_run_start(hold) do
      {:ok, started_at} ->
        since = DateTime.add(started_at, -@skew_s, :second)
        covered_since(ctx, since)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp covered_since(%{operation: :empty_trash} = ctx, since) do
    {:ok, Map.put(ctx, :covered_until, since)}
  end

  defp covered_since(%{operation: :delete_form} = ctx, since) do
    if Operations.submissions_since?(ctx.args["form_id"], since, ctx.org, ctx.actor),
      do: {:not_covered, :not_covered},
      else: {:ok, ctx}
  end

  defp held_run_start(%OperationHold{run_id: run_id}) when is_binary(run_id) do
    case Backups.list_runs(
           query: [filter: [id: run_id], select: [:id, :started_at], limit: 1],
           actor: Backups.system(),
           authorize_with: :error
         ) do
      {:ok, [%{started_at: %DateTime{} = at}]} -> {:ok, at}
      {:ok, _none} -> {:error, {:keep, :set_missing}}
      {:error, error} -> {:error, {:read_runs, error_tag(error)}}
    end
  end

  defp held_run_start(_hold), do: {:error, {:keep, :set_missing}}

  # A `.keep` that couldn't be made is this set's problem: another backup
  # may be held, while a try is left.
  # Anything else (a hold or run that couldn't be read, a hold that isn't
  # `:ready` any more) blocks, override or not, as `Holds.claim/2` decides.
  defp retry_claim(ctx, reason, attempt) do
    cond do
      not keep_failure?(reason) -> {:error, reason}
      attempt < @max_backups -> backups(ctx, attempt + 1)
      true -> no_hold(ctx, {:error, reason})
    end
  end

  defp keep_failure?(:keep_timeout), do: true
  defp keep_failure?({:keep, _reason}), do: true
  defp keep_failure?(_reason), do: false

  defp refuse(hold, reason) do
    case Before.refuse(hold, reason) do
      {:ok, _refused} ->
        :ok

      {:error, _not_ready} ->
        Logger.info("Backup hold #{hold.id} not refused: it isn't ready any more")
    end
  end

  # The claimed hold (`:running`) already records that it started; the
  # job's mark is a second record, and its failure is only logged.
  defp held(ctx, hold) do
    broadcast(ctx, %{status: :running})
    _recorded = started(ctx)

    case delete(ctx) do
      {:ok, result} ->
        settle_hold(Before.succeed(hold), hold, "succeeded")
        {:done, %{result: result}}

      {:error, reason} ->
        settle_hold(Before.fail(hold, reason), hold, "failed")
        {:error, {:operation_failed, reason, :held}}
    end
  end

  defp settle_hold({:ok, _hold}, _hold_before, _how), do: :ok

  defp settle_hold({:error, error}, hold, how) do
    Logger.error(
      "Backup hold #{hold.id}: the operation #{how}, and the hold couldn't record it " <>
        "(#{error_tag(error)}). The sweeper marks it stuck after 24 hours"
    )
  end

  defp unheld(ctx, why) do
    Logger.warning(
      "#{ctx.operation} runs without a held backup: " <>
        Before.describe(why_reason(why, ctx.operation))
    )

    # No hold says it started: the job's own mark is the only record, so
    # without it nothing is deleted (a sweep would take a killed job for
    # one that never began).
    case started(ctx) do
      :ok ->
        broadcast(ctx, %{status: :running})

        case delete(ctx) do
          {:ok, result} -> {:done, %{result: result, unheld: why}}
          {:error, reason} -> {:error, {:operation_failed, reason, :unheld}}
        end

      :error ->
        {:error, :not_recorded}
    end
  end

  defp why_reason({:skipped, :operation_off}, operation), do: {:operation_off, operation}
  defp why_reason({_skipped_or_overridden, reason}, _operation), do: reason

  # The deletion as the admin. A crash is a failure of the operation, with
  # its type only in the log: its message could quote a row.
  defp delete(%{operation: :empty_trash} = ctx) do
    case DateTime.from_iso8601(ctx.args["cutoff"] || "") do
      {:ok, cutoff, _offset} ->
        cutoff = earliest(cutoff, Map.get(ctx, :covered_until))
        safely(ctx, fn -> {:ok, Operations.empty_trash(ctx.org, ctx.actor, cutoff)} end)

      {:error, _} ->
        {:error, :no_cutoff}
    end
  end

  defp delete(%{operation: :delete_form} = ctx) do
    case ctx.args["form_id"] do
      form_id when is_binary(form_id) ->
        safely(ctx, fn -> Operations.delete_form(form_id, ctx.org, ctx.actor) end)

      _missing ->
        {:error, :no_form}
    end
  end

  defp earliest(cutoff, nil), do: cutoff

  defp earliest(cutoff, covered_until),
    do: if(DateTime.compare(covered_until, cutoff) == :lt, do: covered_until, else: cutoff)

  defp safely(ctx, fun) do
    fun.()
  rescue
    error ->
      Logger.error("#{ctx.operation} (job #{ctx.job_id}) raised #{inspect(error.__struct__)}")
      {:error, error.__struct__}
  catch
    kind, _reason ->
      Logger.error("#{ctx.operation} (job #{ctx.job_id}) stopped (#{kind})")
      {:error, kind}
  end

  # The deletion is about to start: a sweep that finds this job killed
  # never says nothing was deleted, nor reopens its form (#3840). Before
  # the first delete, with or without a hold. `:ok` or `:error`.
  defp started(ctx), do: Operations.mark_job(ctx.job_id, %{"started" => true})

  ## The end

  # Every end stamps the job `settled` once its own reopen and broadcast
  # have run (`Operations.mark_job/2`): a job that is over without it was
  # killed, and the sweep handles it (`KilnCMS.Backups.Before.Orphans`,
  # #3840). Killed in between, the sweep does it again: reopening is a
  # no-op on an open form, and the page may hear `:failed` twice. A reopen
  # that the database didn't answer is left to the sweep the same way: no
  # `settled` (#3852).
  defp settle(result, ctx) do
    {returned, reopened} = finish(result, ctx)
    # `told`: the page has heard why, so the sweep only opens the form.
    mark = if reopened == :retry, do: "told", else: "settled"
    _recorded = Operations.mark_job(ctx.job_id, %{mark => true})
    returned
  end

  defp finish({:done, outcome}, ctx) do
    broadcast(ctx, Map.put(outcome, :status, :done))
    {:ok, :ok}
  end

  defp finish({:refused, reason}, ctx) do
    reopened = reopen(ctx)
    refused(ctx, reason)
    Logger.warning("#{ctx.operation} (job #{ctx.job_id}) did nothing: #{Holds.kind(reason)}")
    {{:cancel, reason}, reopened}
  end

  defp finish({:error, {:operation_failed, reason, held}}, ctx) do
    broadcast(ctx, %{
      status: :failed,
      reason: Holds.kind(reason),
      message: failed_message(held),
      operation_failed: true,
      backup_held: held == :held
    })

    {{:error, "the #{ctx.operation} failed: #{Holds.kind(reason)}"}, :ok}
  end

  defp finish({:error, reason}, ctx) do
    reopened = reopen(ctx)
    refused(ctx, reason)
    Logger.warning("#{ctx.operation} (job #{ctx.job_id}) blocked: #{Holds.kind(reason)}")
    {{:cancel, reason}, reopened}
  end

  # A form the request closed to new submissions (`was_active`) and that
  # wasn't deleted is opened again, as the admin who asked, when that admin
  # still may (else it stays closed, which loses nothing) and no other
  # delete of it is queued. `:retry` when that couldn't be read.
  defp reopen(%{operation: :delete_form, args: %{"was_active" => true} = args} = ctx) do
    form_id = args["form_id"]

    with true <- is_binary(form_id),
         {:ok, actor, org} <- admin(ctx) do
      case Operations.reopen_form(form_id, org, actor, ref: ctx.ref) do
        {:ok, :deleting} ->
          Logger.warning("Form #{form_id} left closed: another delete of it is queued")
          :ok

        {:ok, _opened_or_nothing_to_open} ->
          :ok

        {:error, :unreadable} ->
          Logger.warning("Form #{form_id} not reopened yet: the next hold sweep tries again")
          :retry

        {:error, error} ->
          Logger.warning("Couldn't reopen form #{form_id}: #{error_tag(error)}")
          :ok
      end
    else
      {:error, _unreadable} -> :retry
      _refused_or_no_form -> :ok
    end
  end

  defp reopen(_ctx), do: :ok

  # Nothing was deleted, and no backup is kept for it.
  defp refused(ctx, reason) do
    broadcast(ctx, %{
      status: :failed,
      reason: reason,
      message: Before.describe(reason),
      operation_failed: false,
      backup_held: false
    })
  end

  # The deletion's own error is never described: it could quote a row.
  defp failed_message(:held) do
    "The deletion failed part-way. The backup taken before it is kept until a platform " <>
      "admin releases it on the Backups page."
  end

  defp failed_message(:unheld) do
    "The deletion failed part-way, and no backup is kept for it. Check what is left " <>
      "before you ask again."
  end

  defp broadcast(ctx, event),
    do: Operations.broadcast(ctx.org_id, ctx.ref, ctx.operation, ctx.args["form_id"], event)

  defp config(key, default) do
    :kiln_cms |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
  end

  defp error_tag(%{__struct__: module}), do: inspect(module)
  defp error_tag(other), do: Holds.kind(other)
end
