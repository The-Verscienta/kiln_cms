defmodule KilnCMS.Jobs.PrivateArgs do
  @moduledoc """
  Job arguments that must not outlive their job (#2992).

  A job's `args` are written to `oban_jobs`, printed by Oban's logger on every
  start and stop, and attached to the `extra` of any Sentry event the job
  raises. The Pruner deletes the row after a week. For most jobs that is
  harmless: the args are ids. For a few it is not, because the args carry what
  a visitor or an editor wrote:

    * `KilnCMS.Forms.NotificationWorker` and `KilnCMS.Forms.AutoresponderWorker`
      carried the submitted form `data` (and the autoresponder its `to`
      address). They now carry the submission's id and read the submission
      back when they run; `data` and `to` are only in jobs queued by a release
      before 1.11, which the workers no longer read (#3445) and cancel.
    * `KilnCMS.Automation.DispatchWorker` and `KilnCMS.Automation.RuleWorker`
      carry the event's `payload`, the serialized document (drafts included),
      as it was when the event fired. A rule's reaction needs that snapshot, so
      it cannot be read back by id. It is written sealed (`"sealed"`,
      `seal/1`). The clear `"payload"` is only in jobs queued by a release
      before 1.12, which the workers no longer read (#3445) and cancel.
    * `KilnCMS.Notifications.WorkflowMailWorker` and
      `KilnCMS.Notifications.TaskMailWorker` carried the recipient's address,
      the content's title, the actor's name and a comment excerpt or task note
      (#3019). They now carry ids and read the rest back when they run; those
      keys are only in jobs queued by a release before 1.11, which the
      workers no longer read (#3888) and cancel. Registered for the Sentry
      filter too: a failure in their helpers holds the recipient's account in
      its stack frames.

  The keys of a shape no release writes any more stay registered: rows that
  hold them can outlive the readers (a job still queued at the upgrade, a
  finished row the Pruner has not reached, a restored backup), and the scrub
  and the Sentry filter must still cover them.

  Not registered, because their args are ids only: the backup report jobs
  (#2229). `KilnCMS.Backups.ReportWorker` carries the run's id and the
  `finished_at` of its outcome, `KilnCMS.Backups.ReportMailWorker` those and
  the recipient's account id. Both read the run, the recipient and their
  address back when they run, so no error text, address or site name is
  ever written to a job row. `ReportMailWorker` is not registered for the
  frame scrub either: its `user_id` is one of its unique keys, so it must stay.

  Whichever shape a job carries, the keys `registry/0` names are dropped from
  its row once the job is finished (`finishing/4`), and
  `KilnCMS.Jobs.PrivateArgsScrub` drops them from finished rows that still hold
  them. `KilnCMS.SentryFilter` drops them from a Sentry event's `extra.args`,
  and drops the stack frames' variables, for a job of a registered worker.

  ## Unsent mail

  A mail worker that cancels a job whose shape it no longer reads passes
  `unsent: true` to `finishing/4`, which writes `"unsent" => true` into the
  row in the same update that drops the private keys (#3888). `finishing/4`
  runs before Oban records the job's outcome, so a node lost in between
  leaves the job executing without its keys, and `Oban.Lifeline` queues it
  again. The marker tells that run the mail was never sent, so the worker
  cancels again rather than completing the job as one an earlier release
  delivered. `KilnCMS.Mail` reads it too, to list the job as a delivery
  failure. It is not private, and stays in the row.

  ## Frames only

  `KilnCMS.Backups.StepWorker` carries no private args (a chain, a step, a
  stamp), so it is not in `registry/0` and `registered?/1` is false for it.
  But a step that encrypts a backup (#3824) holds the plaintext it is
  sealing in its frames, a database dump's or a media archive's bytes, so
  `frames_private?/1` names it, and `KilnCMS.SentryFilter` drops its stack
  frames' variables as it does a registered worker's. Its args stay.

  `KilnCMS.Mail` keeps its own mail-message keys (`KilnCMS.Mail.forget_body/1`,
  `KilnCMS.Mail.Scrub`) for the account mail it queues; this module covers
  every other worker's. `KilnCMS.Mail.DeliveryWorker` is therefore not
  registered, as its finished rows keep their address for the delivery panel,
  but it does cancel a job queued by a release before 1.11 through
  `finishing/4`, with those keys (#3045).
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias KilnCMS.Keys.Vault

  # Worker name, as Oban stores it in `oban_jobs.worker` and Sentry's Oban
  # integration puts it in `extra.worker` (no `Elixir.` prefix), to the arg
  # keys that hold private data. Strings rather than modules so a lookup by
  # the stored name never has to create an atom.
  @registry %{
    "KilnCMS.Forms.NotificationWorker" => ~w(data),
    "KilnCMS.Forms.AutoresponderWorker" => ~w(data to),
    "KilnCMS.Automation.DispatchWorker" => ~w(payload sealed),
    "KilnCMS.Automation.RuleWorker" => ~w(payload sealed),
    "KilnCMS.Notifications.WorkflowMailWorker" => ~w(to title actor_name excerpt),
    "KilnCMS.Notifications.TaskMailWorker" => ~w(to note actor_name)
  }

  # Workers whose args are not private but whose frames can be: see "Frames
  # only" in the moduledoc. Stored names, as in `@registry`.
  @frames_private ["KilnCMS.Backups.StepWorker"]

  @doc "Every registered worker name and the arg keys `forget/3` drops from its jobs."
  @spec registry() :: %{String.t() => [String.t()]}
  def registry, do: @registry

  @doc """
  The private arg keys of `worker` (a module or the name Oban stores), `[]`
  for a worker that is not registered.
  """
  @spec keys(module() | String.t() | nil) :: [String.t()]
  def keys(nil), do: []
  def keys(worker), do: Map.get(@registry, Oban.Worker.to_string(worker), [])

  @doc "Whether `worker` (a module or the name Oban stores) has private args."
  @spec registered?(module() | String.t() | nil) :: boolean()
  def registered?(worker), do: keys(worker) != []

  @doc """
  Whether a Sentry event of `worker` (a module or the name Oban stores) must
  lose its stack frames' variables: a registered worker (`registered?/1`) or
  one whose frames alone can hold private data ("Frames only" above).
  """
  @spec frames_private?(module() | String.t() | nil) :: boolean()
  def frames_private?(nil), do: false

  def frames_private?(worker),
    do: registered?(worker) or Oban.Worker.to_string(worker) in @frames_private

  @doc "The workers whose frames alone are private (\"Frames only\" in the moduledoc)."
  @spec frames_only() :: [String.t()]
  def frames_only, do: @frames_private

  @doc """
  Encrypt `value` (anything `Jason` encodes) for a job's args, with
  `KilnCMS.Keys.Vault`, as base64 so it survives the JSON column.
  """
  @spec seal(term()) :: String.t()
  def seal(value), do: value |> Jason.encode!() |> Vault.encrypt() |> Base.encode64()

  @doc """
  Decrypt what `seal/1` wrote. `{:error, :unreadable}` when it does not open
  under any `secret_key_base` this deployment knows (rotated without
  `PREVIOUS_SECRET_KEY_BASE`), or is not something `seal/1` wrote.
  """
  @spec open(term()) :: {:ok, term()} | {:error, :unreadable}
  def open(sealed) when is_binary(sealed) do
    with {:ok, ciphertext} <- Base.decode64(sealed),
         {:ok, json} <- Vault.decrypt(ciphertext),
         {:ok, value} <- Jason.decode(json) do
      {:ok, value}
    else
      _unreadable -> {:error, :unreadable}
    end
  end

  def open(_sealed), do: {:error, :unreadable}

  @doc "The cancel reason for a job whose sealed args `open/1` refused."
  @spec describe_unreadable() :: String.t()
  def describe_unreadable,
    do:
      "job arguments could not be opened: they were sealed under a SECRET_KEY_BASE " <>
        "this deployment no longer has (set PREVIOUS_SECRET_KEY_BASE)"

  @doc """
  Drop `keys` from the stored row of `job`. With `unsent: true`, the same
  update marks the row `"unsent" => true` ("Unsent mail" in the moduledoc).

  Best-effort: a failure is logged and swallowed, because the job's work is
  already done and a raise would make Oban run it again. A job that was never
  inserted (`id: nil`, as in `Oban.Testing.perform_job/3`) is left alone.
  """
  @spec forget(Oban.Job.t(), [String.t()], unsent: boolean() | nil) :: :ok
  def forget(job, keys, opts \\ [])
  def forget(%Oban.Job{id: nil}, _keys, _opts), do: :ok
  def forget(%Oban.Job{}, [], _opts), do: :ok

  def forget(%Oban.Job{id: id, worker: worker}, keys, opts) do
    marker = if opts[:unsent], do: %{"unsent" => true}, else: %{}

    from(j in Oban.Job,
      where: j.id == ^id,
      update: [
        set: [args: fragment("(? - ?::text[]) || ?::jsonb", j.args, ^keys, ^marker)]
      ]
    )
    |> KilnCMS.Repo.update_all([])

    :ok
  rescue
    error ->
      Logger.warning(
        "Could not drop the private arguments of #{worker} job #{id}: " <>
          inspect(error.__struct__)
      )

      :ok
  end

  @doc """
  Run `fun` as `job`'s work and drop `keys` from the job's row once its
  outcome finishes the job, then return the outcome (or re-raise).

  Finished: `:ok`, `{:ok, _}`, `:discard`, `{:discard, _}` and `{:cancel, _}`,
  any other value Oban counts as success, and `{:error, _}` or a raise, exit
  or throw on the job's last attempt (Oban discards it after that). Kept:
  `{:snooze, _}` and a failure with attempts left, because the job runs again
  and needs its args.

  With `unsent: true`, a `{:cancel, _}` also marks the row ("Unsent mail" in
  the moduledoc). Any other outcome never does: the mail may have gone out.
  """
  @spec finishing(Oban.Job.t(), [String.t()], [unsent: boolean()], (-> result)) :: result
        when result: term()
  def finishing(%Oban.Job{} = job, keys, opts \\ [], fun) when is_function(fun, 0) do
    outcome = fun.()
    if finished?(job, outcome), do: forget(job, keys, unsent: opts[:unsent] && cancel?(outcome))
    outcome
  catch
    kind, reason ->
      if last_attempt?(job), do: forget(job, keys)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp cancel?({:cancel, _reason}), do: true
  defp cancel?(_outcome), do: false

  defp finished?(_job, {:snooze, _period}), do: false
  defp finished?(job, {:error, _reason}), do: last_attempt?(job)
  defp finished?(_job, _outcome), do: true

  defp last_attempt?(%Oban.Job{attempt: attempt, max_attempts: max}), do: attempt >= max
end
