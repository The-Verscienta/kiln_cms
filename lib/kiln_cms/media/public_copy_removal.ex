defmodule KilnCMS.Media.PublicCopyRemoval do
  @moduledoc """
  Deletes the public files a media item used before it was restricted to an
  audience: its original, and a video's poster.

  `KilnCMS.CMS.Changes.MigrateMediaStorage` copies the original to private
  storage and points the row at the copy. Until the public files are gone,
  anyone who has the old address can still fetch them, so their removal must
  not depend on the process that restricted the item:

    * the job is inserted in the transaction of the write that restricts the
      item (`job/2`), so it exists exactly when that write committed, whatever
      becomes of the node afterwards;
    * a store that refuses a delete fails the job, and Oban runs it again with
      its usual backoff, 10 attempts over about four and a half hours. A
      file that is already gone counts as deleted: both the Local adapter and
      S3 answer `:ok` for a missing key.

  The Local adapter answers the same for a directory whose volume isn't
  mounted, where the file is back as soon as the volume is. So nothing is
  deleted, and the run fails, while the public directory doesn't look like the
  one Kiln keeps its files in (`KilnCMS.Media.StoreProbe.public_dir_ready/1`).

  One job per item and set of keys is waiting at a time (`unique`): a second
  "Try again", or a purge of an item whose job is still waiting to retry,
  adds none. A job that is running does not count: it may be on its last
  attempt, and a purge that found it there and queued nothing would leave the
  files to no one once it failed. Two jobs of one item are safe beside each
  other (see the lock below). "Try again" on an item whose job is waiting out
  a backoff brings that job forward to now (`retry/1`).

  ## Never a file the row names

  The keys are job arguments, which is data in a table. Before a run deletes
  anything it reads the row, by its id alone and under its lock
  (`KilnCMS.CMS.Changes.LockMediaRow.current_in_any_site/1`):

    * a row of another site, or in another store, than the arguments say is
      not the item the job was queued for: the job is cancelled and deletes
      nothing;
    * every key the row names now, as its original or among its `variants`,
      is left out;
    * a row that is gone (purged) names nothing, and its earlier public files
      are deleted: the purge deletes what the row named when it went, which is
      the private copy, and queues this job for the rest
      (`KilnCMS.CMS.Changes.QueueLeftoverPublicCopyRemoval`).

  Only ever public storage.

  ## The lock is held across the deletes, and each delete is bounded

  The row stays locked until the deletes are done and their outcome is noted
  on it. Keys are random and the pipeline never gives a row an old one back,
  but `:update` accepts `storage_key`, so "nothing names it again" is not
  something the row's own writes rule out; and noting the outcome under the
  same lock is what keeps two jobs of one item from undoing each other's
  note. What bounds the lock instead is the delete: each runs in a task that
  is killed after `delete_timeout_ms/0` (15 seconds) and counts as failed,
  as does one that raises, and one that can't be started because the shared
  task supervisor is full. A job has two or three keys, and `timeout/1` ends
  one that outlives them all.

  Two things the bound does not do. Killing the task does not recall a
  request the store already has: a delete given up as failed may still happen,
  and the next run then finds the file gone. And a job ended by `timeout/1`
  takes its transaction, and so the lock, with it, but not the task: that
  delete runs on without the lock for as long as the store's client waits.
  Both end with the file deleted, which is what the job is for; neither can
  delete a file the row names, because the keys were checked under the lock
  and the pipeline gives a row fresh keys only.

  ## When a file can't be deleted

  From the first failed run the keys are on the row
  (`MediaItem.leftover_public_keys`), and the media library says on the item,
  in the library and in the trash, that the file can still be fetched at its
  old address. A later run that deletes them clears it. Each failure is
  logged as a warning.

  When the last attempt fails, an error is logged and the site's admins get a
  notice in the bell (`KilnCMS.Webhooks.HealthNotice.recipients/1`, the people
  who hear that something of the site's needs an operator). The notice says
  what the run knew of the item: there, with files left; gone (purged), with
  files left; or not known, when the row could not be read or the attempt
  raised, and then it claims neither that the item is gone nor that the files
  are certainly left. A run that deleted the files but could not record it on
  the row says exactly that in the log, and fails so that the next run clears
  the row's note. Nothing runs
  again by itself after that: "Try again" on the item queues a new job
  (`retry/1`). A job stopped by `timeout/1` or by its node is ended without
  running any of its code, so its last attempt says nothing. The keys are
  still on the row from the attempts before, unless the item was purged: then only
  the warnings those attempts logged name them.
  """
  use Oban.Worker,
    queue: :media,
    max_attempts: 10,
    unique: [
      period: :infinity,
      keys: [:media_item_id, :keys],
      # Not `:executing` (see the moduledoc).
      states: [:available, :scheduled, :retryable, :suspended]
    ]

  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.LockMediaRow
  alias KilnCMS.Media
  alias KilnCMS.Media.StoreProbe
  alias KilnCMS.Media.VariantFiles
  alias KilnCMS.Notifications
  alias KilnCMS.Repo
  alias KilnCMS.Storage
  alias KilnCMS.Webhooks.HealthNotice

  @event :restricted_file_still_public
  @content_type "media_item"

  @delete_timeout_ms 15_000
  @max_timeout_ms :timer.minutes(15)

  # Process dictionary key: what a run's deletes did, for the moment between
  # them and the commit (`remove/2`).
  @deletes_done {__MODULE__, :deletes_done}

  @doc "The notification event this module writes."
  @spec event() :: :restricted_file_still_public
  def event, do: @event

  @doc """
  How long one delete may take before it is given up as failed. `config
  :kiln_cms, KilnCMS.Media.PublicCopyRemoval, delete_timeout_ms: …` is a test
  seam.
  """
  @spec delete_timeout_ms() :: pos_integer()
  def delete_timeout_ms do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:delete_timeout_ms, @delete_timeout_ms)
  end

  @doc """
  The job that deletes the public files `keys` of `item`, to insert in the
  transaction that stops the row naming them. It carries the file's name for
  the notice of a job whose row is gone by its last attempt.
  """
  @spec job(struct(), [String.t()]) :: Oban.Job.changeset()
  def job(item, keys) when is_list(keys), do: new(job_args(item, keys))

  defp job_args(item, keys) do
    %{
      media_item_id: item.id,
      org_id: item.org_id,
      profile_id: item.storage_profile_id,
      filename: item.filename,
      keys: keys
    }
  end

  @doc """
  Another round, now, for the public files `item`'s row says are left: the
  media library's "Try again". A job for the same files that is waiting out a
  backoff is brought forward to now, not left for hours with a second click
  doing nothing; with none waiting, one is queued. `:ok` either way, and when
  there is nothing left to delete.
  """
  @spec retry(struct()) :: :ok | {:error, term()}
  def retry(%{leftover_public_keys: [_ | _] = keys} = item) do
    # `replace` writes only fields the new job sets, so the time is set.
    job =
      new(job_args(item, keys),
        scheduled_at: DateTime.utc_now(),
        replace: [scheduled: [:scheduled_at], retryable: [:scheduled_at]]
      )

    with {:ok, _job} <- Oban.insert(job), do: :ok
  end

  def retry(_item), do: :ok

  @doc """
  One attempt in the calling process, right after the restricting write
  committed, so the files don't wait for the queue. Best effort: the job is
  what is relied on, and it finds nothing left to do when this worked.

  `item` is the row as that write locked it, so `keys` are what it named until
  the commit, and nothing has named them since.
  """
  @spec attempt_now(struct(), [String.t()]) :: :ok
  def attempt_now(item, keys) do
    # No look at the volume or the row here, unlike a run of the job: the
    # write has just read the original out of this directory, and this runs
    # among the write's `after_transaction` hooks, which a raise would stop.
    for key <- keys, {:error, reason} <- [Storage.delete(key, item)] do
      Logger.warning(not_deleted(item.id, key, item, reason) <> " A queued job tries again.")
    end

    :ok
  end

  # The deletes one after another, each at its bound, and room for the reads
  # and the note around them. The cap is far past the two or three keys a job
  # has; what a job stopped by it has deleted stays deleted, and the next
  # attempt goes on.
  @impl Oban.Worker
  def timeout(%Oban.Job{args: %{"keys" => keys}}) when is_list(keys),
    do: min(:timer.seconds(30) + length(keys) * delete_timeout_ms(), @max_timeout_ms)

  def timeout(_job), do: :timer.seconds(30)

  @doc """
  The most `timeout/1` gives any job, in milliseconds, which must stay well
  inside the window after which Oban takes a running job for lost.
  """
  @spec max_timeout_ms() :: pos_integer()
  def max_timeout_ms, do: @max_timeout_ms

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"media_item_id" => id, "org_id" => org_id, "keys" => keys} = args,
        attempt: attempt,
        max_attempts: max_attempts
      })
      when is_binary(id) and is_binary(org_id) and is_list(keys) do
    profile_id = args["profile_id"]

    if Enum.all?(keys, &is_binary/1) and (is_nil(profile_id) or is_binary(profile_id)) do
      # What `Storage.locate/1` and `StoreProbe` read off a row. Never an
      # image backend's: an image can't be restricted.
      item = %{
        id: id,
        org_id: org_id,
        storage_profile_id: profile_id,
        image_backend: nil,
        filename: args["filename"]
      }

      attempt(item, keys, attempt >= max_attempts)
    else
      malformed(args)
    end
  end

  def perform(%Oban.Job{args: args}), do: malformed(args)

  defp malformed(args) do
    Logger.error("PublicCopyRemoval refused malformed arguments: #{inspect(args)}")
    {:cancel, :malformed_arguments}
  end

  # The job's own boundary: whatever a last attempt raises (a lost database
  # connection, say), it is the last thing that will ever say these files may
  # be left, so it says so before the job fails as it would have.
  defp attempt(item, keys, last_attempt?) do
    run(item, keys, last_attempt?)
  rescue
    error ->
      if last_attempt?, do: give_up(item, :unknown, keys)
      reraise error, __STACKTRACE__
  catch
    # A pool that times out exits.
    :exit, reason ->
      if last_attempt?, do: give_up(item, :unknown, keys)
      exit(reason)
  end

  defp run(item, keys, last_attempt?) do
    case remove(item, keys) do
      {:ok, {:mismatch, row}} ->
        Logger.error(
          "PublicCopyRemoval refused a job whose arguments do not match media #{row.id}: it " <>
            "names site #{item.org_id} and storage profile " <>
            "#{inspect(item.storage_profile_id)}, and the row is of site #{row.org_id}, " <>
            "storage profile #{inspect(row.storage_profile_id)}. Nothing was deleted."
        )

        {:cancel, :arguments_do_not_match_row}

      {:ok, {_row, []}} ->
        :ok

      {:ok, {row, failed}} ->
        files_left(item, if(row, do: {:present, row}, else: :gone), failed, keys, last_attempt?)

      # The deletes are done, and what is left is known: only the note on
      # the row is not written (and the row lock went with the transaction).
      {:error, {:note_not_written, row, failed, why}} ->
        note_not_written(item, row, failed, keys, why, last_attempt?)

      {:error, reason} ->
        Logger.warning(
          "Media #{item.id}: its row could not be read (#{reason}), so the public " <>
            "files it used before it was restricted were not deleted by this run, and can " <>
            "still be fetched at their old addresses if they are there: " <>
            Enum.join(keys, ", ")
        )

        if last_attempt?, do: give_up(item, :unknown, keys)
        {:error, "the item's row could not be read"}
    end
  end

  defp files_left(item, state, failed, keys, last_attempt?) do
    left = Enum.map(failed, &elem(&1, 0))
    for {key, reason} <- failed, do: Logger.warning(not_deleted(item.id, key, item, reason))
    if last_attempt?, do: give_up(item, state, left)

    # Without the stores' reasons, which can name an account: a job's
    # errors are kept on its row.
    {:error, "#{length(left)} of #{length(keys)} public files could not be deleted"}
  end

  defp note_not_written(item, _row, [], keys, why, last_attempt?) do
    Logger.error(
      "Media #{item.id}: the public files it used before it was restricted are deleted " <>
        "(#{Enum.join(keys, ", ")}), but that could not be recorded on the item (#{why}). " <>
        "If the media library still says a file is public, it is not" <>
        if(last_attempt?,
          do: ": \"Try again\" on the item clears it.",
          else: ". The job runs again to clear it."
        )
    )

    {:error, "the files are deleted, but that could not be recorded on the item"}
  end

  defp note_not_written(item, row, failed, keys, why, last_attempt?) do
    Logger.error(
      "Media #{item.id}: could not record which of its earlier public files are left " <>
        "(#{why}), so the media library may not show it."
    )

    files_left(item, {:present, row}, failed, keys, last_attempt?)
  end

  # `{:ok, {row | nil, [{key, reason}]}}`: the row as it is now, and the keys
  # that are not deleted, each with why; or `{:ok, {:mismatch, row}}`; or
  # `{:error, {:note_not_written, row, failed, why}}`; or another
  # `{:error, reason}` when the row could not be read. The
  # store is resolved first: that is a read of its own, and the transaction
  # below holds a row lock. A store that can't be resolved, or whose directory
  # is away, deletes nothing, and the row is still read, so the keys are noted
  # on it. The note is written before the lock goes (see the moduledoc).
  defp remove(item, keys) do
    site = store(item)
    Process.delete(@deletes_done)

    case Repo.transaction(fn -> remove_locked(item, keys, site) end) do
      {:ok, outcome} -> {:ok, outcome}
      {:error, reason} -> {:error, failed_run(Process.get(@deletes_done), why(reason))}
    end
  after
    Process.delete(@deletes_done)
  end

  defp remove_locked(%{org_id: org_id, storage_profile_id: profile_id} = item, keys, site) do
    case LockMediaRow.current_in_any_site(item.id) do
      {:ok, nil} ->
        {nil, delete_all(keys, site)}

      {:ok, %{org_id: ^org_id, storage_profile_id: ^profile_id} = row} ->
        failed = keys |> Enum.reject(&names?(row, &1)) |> delete_all(site)
        left = Enum.map(failed, &elem(&1, 0))

        # A write that fails rolls this transaction back from inside the
        # action, and what the transaction then answers is that write's
        # error alone. What the deletes did is kept apart from it.
        Process.put(@deletes_done, {row, failed})

        with {:error, why} <- note(row, left, keys -- left), do: Repo.rollback(why)
        {row, failed}

      {:ok, row} ->
        {:mismatch, row}

      {:error, error} ->
        Repo.rollback(error)
    end
  end

  defp failed_run({row, failed}, why), do: {:note_not_written, row, failed, why}
  defp failed_run(nil, why), do: why

  # A reason can be a whole changeset, with the row in it: only what an
  # exception says of itself is logged.
  defp why(reason) when is_exception(reason), do: Exception.message(reason)
  defp why(reason) when is_binary(reason), do: reason
  defp why(_reason), do: "the database refused it"

  defp delete_all(keys, site) do
    for key <- keys, {:error, reason} <- [delete(key, site)], do: {key, reason}
  end

  defp store(item) do
    with :ok <- StoreProbe.public_dir_ready(item), do: Storage.locate(item)
  end

  defp delete(_key, {:error, reason}), do: {:error, reason}

  # In a task, so that a store that hangs or a client that raises is a failed
  # delete, not a job that holds the row's lock or ends without a word.
  defp delete(key, {:ok, site}) do
    with {:ok, task} <- start_delete(key, site) do
      case Task.yield(task, delete_timeout_ms()) || Task.shutdown(task, :brutal_kill) do
        {:ok, :ok} -> :ok
        {:ok, {:error, reason}} -> {:error, reason}
        {:exit, _reason} -> {:error, :delete_raised}
        nil -> {:error, :timeout}
      end
    end
  end

  # The supervisor is shared and bounded, and `async_nolink/2` raises when it
  # is full (and exits when it is down). Either is a delete that did not
  # happen, for this key, and the run goes on to note it and to tell.
  defp start_delete(key, site) do
    {:ok,
     Task.Supervisor.async_nolink(KilnCMS.TaskSupervisor, fn -> Storage.delete(key, site) end)}
  rescue
    RuntimeError -> {:error, :no_task_capacity}
  catch
    :exit, _reason -> {:error, :no_task_capacity}
  end

  # A key the row names is in use, whatever a job says.
  defp names?(row, key) do
    named? = row.storage_key == key or key in VariantFiles.keys(row.variants)

    if named? do
      Logger.warning(
        "Media #{row.id}: its row names the file #{key} again, so the file is kept and " <>
          "not deleted as an earlier public copy."
      )
    end

    named?
  end

  # Only a row whose note would change is written: one that has keys to add,
  # or some of the removed ones noted.
  defp note(row, left, removed) do
    noted = row.leftover_public_keys || []

    if left -- noted != [] or Enum.any?(removed, &(&1 in noted)) do
      changes = %{left: left, removed: removed}

      case CMS.note_media_public_copies(row, changes, actor: Media.system(), tenant: row.org_id) do
        {:ok, _row} -> :ok
        {:error, error} -> {:error, Exception.message(error)}
      end
    else
      :ok
    end
  end

  # `state` is what the run knew of the item: `{:present, row}`, `:gone`
  # (purged), or `:unknown` (its row could not be read, or the run raised).
  defp give_up(item, state, left) do
    Logger.error(give_up_line(item, state, left))
    tell_admins(item, state)
    :ok
  end

  defp give_up_line(item, :unknown, keys) do
    "Media #{item.id} was restricted to an audience, and after every attempt it is not " <>
      "known whether the public files it used before are deleted: the last attempt did " <>
      "not finish. If they are still in #{Storage.describe(item, :public)}, anyone who has " <>
      "their old addresses can fetch them. Check for them there and delete them, or use " <>
      "\"Try again\" on the item in the media library: #{Enum.join(keys, ", ")}"
  end

  defp give_up_line(item, _state, left) do
    "Media #{item.id} was restricted to an audience, but #{length(left)} of the public " <>
      "files it used before could not be deleted after every attempt, and can still be " <>
      "fetched by anyone who has their old addresses. Delete them from " <>
      "#{Storage.describe(item, :public)}, or use \"Try again\" on the item in the media " <>
      "library: #{Enum.join(left, ", ")}"
  end

  # Without a row the notice is made of the job's own arguments.
  # `Notifications.record_in_app/1` never raises; reading the recipients can.
  defp tell_admins(item, state) do
    name =
      case state do
        {:present, row} -> row.filename
        _gone_or_unknown -> item.filename || item.id
      end

    for admin <- HealthNotice.recipients(item.org_id) do
      Notifications.record_in_app(%{
        user_id: admin.id,
        org_id: item.org_id,
        event: @event,
        content_type: @content_type,
        content_id: item.id,
        block_id: nil,
        title: String.slice(name, 0, 200),
        excerpt: excerpt(state),
        details: %{"item" => item_state(state)},
        actor_id: nil,
        actor_name: nil
      })
    end

    :ok
  rescue
    error ->
      Logger.error(
        "Media #{item.id}: the site's admins were not told that its earlier public copy " <>
          "may be left: #{Exception.message(error)}"
      )

      :ok
  end

  defp item_state({:present, _row}), do: "present"
  defp item_state(:gone), do: "gone"
  defp item_state(:unknown), do: "unknown"

  defp excerpt({:present, _row}) do
    "The public copy it had before it was restricted could not be deleted and can still be " <>
      "fetched at its old address."
  end

  defp excerpt(:gone) do
    "The public copy it had before it was restricted could not be deleted and can still be " <>
      "fetched at its old address. The item itself is no longer in the media library: the " <>
      "server log names the files."
  end

  defp excerpt(:unknown) do
    "Kiln could not confirm that the public copy it had before it was restricted is " <>
      "deleted. It may still be fetched at its old address."
  end

  defp not_deleted(id, key, item, reason) do
    "Media #{id} was restricted to an audience, but the file #{key} it used before in " <>
      "#{Storage.describe(item, :public)} could not be deleted (#{inspect(reason)}), so it " <>
      "can still be fetched at its old address."
  end
end
