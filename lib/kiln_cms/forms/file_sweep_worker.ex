defmodule KilnCMS.Forms.FileSweepWorker do
  @moduledoc """
  Deletes the files of form entries that are gone, and of uploads that never
  became an entry (part of #2263).

  For each due row (`KilnCMS.CMS.FormFile`, `:due`): claim it, look for the file
  in the store **the row names**, delete it, then delete the row. A row is
  claimed only while it has no entry, and a claimed row can't get one, so a file
  in use is never deleted.

  ## What keeps a row

  Anything but a certain deletion. A row that goes without its file leaves a
  visitor's document that nothing knows about. And a store says "deleted" of a
  file it never had, as when the private bucket setting names another bucket or
  a volume isn't mounted. So the file is looked for first. One that isn't there
  takes its row with it only in a store that Kiln knows
  (`KilnCMS.Storage.Marker.confirm/1`, as for a held media upload), and only if
  it was stored after Kiln marked that store.

  Two kinds of row have a reason of their own for a missing file, and need not
  be younger than the marker: one that was never seen stored (the upload failed
  or was cut off), and one an earlier run found and set out to delete. In a plain
  directory, which never gets a marker, they go if it holds an older file. What
  that can't tell: an upload whose answer was lost, made while the setting named
  a wrong bucket that has since been put right.

  Otherwise the row stays and one line per store is logged: the hourly run
  looks again, and once the right store is back the files are deleted.

  Rows that failed before come last, so they never hold up the others. A store
  that three files in a row could not reach, or that 25 are missing from, is left
  alone for the rest of the run, and the others go on. So is a store that has
  the files and would not delete three in a row: one that reads and refuses or
  hangs on a delete would otherwise be asked for every row. Only a delete that
  works clears that count, never a file that is merely found.

  ## When it runs

  Hourly (`:form_file_sweep_cron`, default `"20 * * * *"`;
  `KILN_FORM_FILE_SWEEP_CRON`, `false` turns it off), when it queues one job for
  each site that has such files, so that no site waits for another's. And once
  for one site right after a deletion left files behind
  (`KilnCMS.Forms.Files.sweep_released/1`). That job is not deduplicated: one
  already waiting may start before this deletion commits, and miss it. It takes
  only files no run has tried yet, so a second one has nothing to do.

  It shares the one slot of `media_maintenance` with the media sweeps: a store
  that hangs holds those up, never uploads or mail.

  Its arguments are at most the site's id and `released`. A storage key in a
  job's arguments would be a request to delete any private file.

  Logs name a row's id and its store, never the file's name or key.
  """
  use Oban.Worker, queue: :media_maintenance, max_attempts: 5

  require Logger

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.{CMS, Repo, Storage, SystemActor}
  alias KilnCMS.Media.StoreProbe
  alias KilnCMS.Storage.{Local, LocalVolume, Marker}

  @batch 100
  @one_waiting [period: :infinity, states: [:available, :scheduled, :retryable]]
  # Files in a row, after which a store is left alone: one that doesn't answer
  # a probe or a delete costs up to 10 seconds each; one that answers "not
  # here" costs less.
  @unreachable_limit 3
  @kept_limit 25

  @typedoc """
  Rows removed with their file; `failed`, what a retry may settle; and `kept`,
  rows that wait for their store to be the right one.
  """
  @type result :: %{
          deleted: non_neg_integer(),
          failed: non_neg_integer(),
          kept: non_neg_integer()
        }

  @doc """
  The actor the sweep runs as, admitted to `FormFile`'s `:due`, `:claim`,
  `:start_delete` and `:remove`.
  """
  @spec system() :: term()
  def system, do: SystemActor.resolve(:form_file_sweep)

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(15)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, attempt: attempt}) do
    case args do
      %{"org_id" => org_id} ->
        # What a first attempt couldn't delete has been tried, so a retry takes
        # those too. It would find nothing new about the rows that are kept.
        case run(org_id, only_new: args["released"] == true and attempt == 1) do
          %{failed: 0} -> :ok
          %{failed: failed} -> {:error, "form files: #{failed} could not be deleted yet"}
        end

      _every_site ->
        enqueue_sites()
    end
  end

  # Asks the table for ids alone, across sites; each job reads its own.
  defp enqueue_sites do
    from(f in "form_files",
      where: is_nil(f.form_submission_id),
      distinct: true,
      select: type(f.org_id, Ecto.UUID)
    )
    |> Repo.all()
    |> Enum.each(&Oban.insert!(new(%{org_id: &1}, unique: @one_waiting)))
  end

  @doc """
  Sweeps the site `org_id`; see the moduledoc. With `only_new: true`, only rows
  that no run has claimed before.
  """
  @spec run(Ash.UUID.t(), only_new: boolean()) :: result()
  def run(org_id, opts \\ []) do
    acc = %{
      only_new: Keyword.get(opts, :only_new, false),
      deleted: 0,
      failed: 0,
      # {store, why} => {rows, the first one's id}
      kept: %{},
      # store => files in a row it could not be reached for, or didn't have
      unreachable: %{},
      missing: %{},
      # store => deletes in a row it refused or did not answer
      undeletable: %{},
      # store => what `Marker.confirm/1` said, asked once
      confirmed: %{},
      began: DateTime.utc_now()
    }

    acc = sweep_site(org_id, acc)
    log_kept(acc.kept)

    %{
      deleted: acc.deleted,
      failed: acc.failed,
      kept: acc.kept |> Map.values() |> Enum.map(fn {rows, _id} -> rows end) |> Enum.sum()
    }
  end

  # Until the list is empty. Each row it returns is claimed, and so leaves it,
  # or stops the site.
  defp sweep_site(org_id, acc) do
    case CMS.list_due_form_files(acc.began, @batch, skipped(acc), read_opts(org_id)) do
      {:ok, []} ->
        acc

      {:ok, files} ->
        case Enum.reduce_while(files, acc, &sweep_file/2) do
          {:stopped, acc} -> acc
          acc -> sweep_site(org_id, acc)
        end

      {:error, error} ->
        Logger.warning("form files: site #{org_id} could not be read: #{kind(error)}")
        %{acc | failed: acc.failed + 1}
    end
  end

  defp skipped(acc) do
    stores =
      Enum.uniq(Map.keys(acc.unreachable) ++ Map.keys(acc.missing) ++ Map.keys(acc.undeletable))

    alone = Enum.filter(stores, &left_alone?(&1, acc))

    %{
      only_new: acc.only_new,
      skip_operator: nil in alone,
      skip_profiles: Enum.reject(alone, &is_nil/1)
    }
  end

  defp left_alone?(store, acc) do
    Map.get(acc.unreachable, store, 0) >= @unreachable_limit or
      Map.get(acc.undeletable, store, 0) >= @unreachable_limit or
      Map.get(acc.missing, store, 0) >= @kept_limit
  end

  defp sweep_file(file, acc) do
    if left_alone?(store(file), acc),
      do: {:cont, acc},
      else: claim_and_settle(file, acc)
  end

  defp claim_and_settle(file, acc) do
    case taken(fn -> CMS.claim_form_file(file, opts(file.org_id)) end) do
      {:ok, claimed} ->
        {:cont, settle(claimed, acc)}

      # Attached, or removed by another run, since it was read.
      :gone ->
        {:cont, acc}

      # Not claimed, so the list would return it again.
      {:error, error} ->
        Logger.warning("form files: row #{file.id} could not be claimed: #{kind(error)}")
        {:halt, {:stopped, %{acc | failed: acc.failed + 1}}}
    end
  end

  defp settle(file, acc) do
    {acc, decision} = decide(file, probe(file), acc)

    case decision do
      {:unreachable, why} ->
        failed(file, why, in_a_row(acc, :unreachable, file))

      {:keep, _why} = keep ->
        settle_answered(file, keep, in_a_row(acc, :missing, file))

      decision ->
        acc = %{
          acc
          | unreachable: Map.delete(acc.unreachable, store(file)),
            missing: Map.delete(acc.missing, store(file))
        }

        settle_answered(file, decision, acc)
    end
  end

  defp in_a_row(acc, what, file),
    do: Map.update!(acc, what, &Map.update(&1, store(file), 1, fn n -> n + 1 end))

  defp settle_answered(file, {:keep, why}, acc) do
    kept =
      Map.update(acc.kept, {Storage.describe(file, :private), why}, {1, file.id}, fn {rows, id} ->
        {rows + 1, id}
      end)

    %{acc | kept: kept}
  end

  defp settle_answered(file, :drop_row, acc), do: removed(file, remove_row(file), acc)

  # Noted first: when the delete works and its answer, or the row's removal,
  # gets lost, the next run finds no file and has to know why.
  defp settle_answered(file, :delete, acc) do
    case taken(fn -> CMS.start_form_file_delete(file, opts(file.org_id)) end) do
      {:ok, file} -> delete(file, acc)
      :gone -> acc
      {:error, reason} -> failed(file, kind(reason), acc)
    end
  end

  # That the file was found says nothing about whether the store deletes: only
  # a delete that worked ends a run of refused ones.
  defp delete(file, acc) do
    case delete_file(file) do
      :ok ->
        acc = %{acc | undeletable: Map.delete(acc.undeletable, store(file))}
        removed(file, remove_row(file), acc)

      {:error, reason} ->
        failed(file, kind(reason), in_a_row(acc, :undeletable, file))
    end
  end

  defp removed(_file, :ok, acc), do: %{acc | deleted: acc.deleted + 1}
  defp removed(_file, :gone, acc), do: acc
  defp removed(file, {:error, reason}, acc), do: failed(file, kind(reason), acc)

  defp failed(file, why, acc) do
    Logger.warning(
      "form files: row #{file.id} kept, its file could not be deleted from " <>
        "#{Storage.describe(file, :private)}: #{why}"
    )

    %{acc | failed: acc.failed + 1}
  end

  # ── Deciding ───────────────────────────────────────────────────────────────

  defp probe(file) do
    [{_file, verdict}] = StoreProbe.check([file])
    verdict
  end

  defp decide(_file, :present, acc), do: {acc, :delete}
  defp decide(_file, {:unreachable, _why} = verdict, acc), do: {acc, verdict}

  defp decide(_file, {:unsure, why}, acc),
    do: {acc, {:keep, "the store would not say whether their files are there (#{why})"}}

  defp decide(file, :gone, acc) do
    acc = %{
      acc
      | confirmed: Map.put_new_lazy(acc.confirmed, store(file), fn -> Marker.confirm(file) end)
    }

    # Asked again: the volume may have been mounted since the first look.
    case decide_gone(file, acc.confirmed[store(file)]) do
      :drop_row ->
        case probe(file) do
          :gone -> {acc, :drop_row}
          verdict -> decide(file, verdict, acc)
        end

      keep ->
        {acc, keep}
    end
  end

  defp decide_gone(file, {:ok, since}) do
    if explained?(file) or DateTime.after?(file.inserted_at, since),
      do: :drop_row,
      else:
        {:keep,
         "their files are not there, but they were uploaded before Kiln marked this store, so " <>
           "they may be in another one"}
  end

  # The release's own directory (`KilnCMS.Storage.LocalVolume`).
  defp decide_gone(file, :no_marker), do: decide_by_age(file)

  defp decide_gone(file, {:unsure, why}) do
    if explained?(file) and plain_directory?(file),
      do: decide_by_age(file),
      else: {:keep, why}
  end

  defp decide_by_age(file) do
    if Local.holds_file_from_before?(:private, file.inserted_at),
      do: :drop_row,
      else:
        {:keep,
         "the private directory doesn't hold their files, nor any older one, as when its " <>
           "volume isn't mounted"}
  end

  # Something other than the store says why the file is missing.
  defp explained?(file), do: is_nil(file.stored_at) or not is_nil(file.delete_started_at)

  # One that is not a volume, so it can't be marked (`LocalVolume`).
  defp plain_directory?(file) do
    is_nil(store(file)) and Storage.adapter() == Local and not Local.on_volume?(:private) and
      LocalVolume.status(:private) == :unmarked
  end

  # ── Deleting ───────────────────────────────────────────────────────────────

  # One row must not stop the rest: a store's client can raise.
  defp delete_file(file) do
    Storage.delete_private(file.storage_key, file)
  rescue
    error -> {:error, error}
  end

  defp remove_row(file) do
    with {:ok, _none} <- taken(fn -> CMS.remove_form_file(file, opts(file.org_id)) end), do: :ok
  end

  defp taken(write) do
    case write.() do
      :ok ->
        {:ok, nil}

      {:ok, record} ->
        {:ok, record}

      {:error, %Ash.Error.Invalid{errors: errors} = error} ->
        if Enum.any?(errors, &is_struct(&1, Ash.Error.Changes.StaleRecord)),
          do: :gone,
          else: {:error, error}

      {:error, error} ->
        {:error, error}
    end
  end

  defp store(file), do: file.storage_profile_id

  defp opts(org_id), do: [actor: system(), tenant: org_id]

  # A refused read is an error, not an empty list.
  defp read_opts(org_id), do: opts(org_id) ++ [authorize_with: :error]

  # ── Logging ────────────────────────────────────────────────────────────────

  defp log_kept(kept) do
    for {{store, why}, {rows, id}} <- kept do
      Logger.warning(
        "form files: #{rows} deleted entries' files or abandoned uploads in #{store} are not " <>
          "deleted yet: #{why}. Their rows are kept; the first is #{id}"
      )
    end
  end

  # What went wrong, without what a store answered: that names the key.
  defp kind(reason) when is_atom(reason), do: inspect(reason)
  defp kind({:http_error, status, _response}), do: "HTTP #{inspect(status)}"
  defp kind({kind, reason}) when is_atom(kind) and is_atom(reason), do: inspect({kind, reason})
  defp kind(%module{}), do: inspect(module)
  defp kind(_other), do: "an error"
end
