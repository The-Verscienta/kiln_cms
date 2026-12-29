defmodule KilnCMS.Demo.Blobs do
  @moduledoc """
  Media blobs across a demo reset. See `docs/demo-mode.md`.

  A database restore rewinds the `media_items` rows but not the files they
  point at, which live in `KilnCMS.Storage` — a directory or a bucket the
  restore never sees. Two things go wrong without this module, in opposite
  directions:

    * **Uploads leak.** Every file a visitor uploads outlives the row that
      referenced it. On a public demo that is unbounded disk, written by
      strangers.
    * **The golden media breaks.** Worse, and easier to trigger: a visitor who
      purges a golden image from the trash, or rotates one (which regenerates
      its variants and deletes the old ones), deletes files the golden
      snapshot still references. The restore brings the rows back; the files
      stay gone; every reset from then on serves broken images.

  ## Deletes are deferred, and decided at the reset

  In demo mode `KilnCMS.Storage.delete/1` and `delete_private/1` do not delete.
  They append the key to a log beside the golden snapshot (`defer/1`) and
  return `:ok`. Nothing a visitor does can remove a file.

  The reset then deletes, with full knowledge of what the golden state needs:

      candidates = keys the pre-reset database referenced
                 ∪ keys deferred during the session
      deleted    = candidates − keys the restored (golden) database references

  So a file is removed only if the demo created it *and* the golden state does
  not use it. The subtraction is the safety property: a key the golden snapshot
  references is never deleted, whatever happened during the session.

  Only keys Kiln itself recorded are ever candidates — the storage is never
  *listed* — so a demo accidentally sharing a bucket with another deployment
  deletes nothing that deployment wrote. What that leaves behind is an upload
  that failed before any row or deferral recorded it, the same residue a
  production deployment has.
  """

  require Logger

  alias KilnCMS.Repo
  alias KilnCMS.Storage

  @log "deferred-deletes"

  # Every storage key the application writes lives on `media_items`: the
  # original in `storage_key`, each derived file (responsive variants, the A/V
  # poster) as `variants.<label>.key`. Except the files attached to form
  # entries (#2263), which are on `form_files`. Raw SQL rather than an Ash read so
  # soft-deleted (archived) rows count — their files are still referenced — and
  # so no policy or tenant scoping can hide a row.
  #
  # The CASE keeps `jsonb_each` off a non-object `variants`, which it raises on.
  @keys_sql """
  SELECT storage_key FROM media_items WHERE storage_key IS NOT NULL
  UNION
  SELECT v.value ->> 'key'
  FROM media_items m
  CROSS JOIN LATERAL jsonb_each(
    CASE WHEN jsonb_typeof(m.variants) = 'object' THEN m.variants ELSE '{}'::jsonb END
  ) AS v
  WHERE v.value ->> 'key' IS NOT NULL
  UNION
  SELECT storage_key FROM form_files
  """

  @doc """
  Every storage key the connected database references.

  `{:error, _}` rather than an empty list on failure: the caller subtracts the
  *golden* keys from the candidates, and an empty golden set would make every
  file a candidate.

  A sorted list, not a `MapSet`: callers build their set once, from one
  construction path. A helper that returns `MapSet.new()` on one branch and
  `MapSet.new(rows, fun)` on another loses MapSet's opacity under OTP 29's
  dialyzer.
  """
  @spec referenced_keys() :: {:ok, [String.t()]} | {:error, term()}
  def referenced_keys do
    case Repo.query(@keys_sql, []) do
      {:ok, %{rows: rows}} -> {:ok, rows |> Enum.map(fn [key] -> key end) |> Enum.sort()}
      {:error, error} -> {:error, error}
    end
  rescue
    error -> {:error, error}
  end

  # The keys of files in the operator's store — what `reap/2` deletes from and
  # what a golden snapshot's media lives in. A backend item's file is in its
  # image backend (#1955), and a site's own store never holds golden files
  # (`KilnCMS.Storage.delete/2`), so neither is checked here.
  @operator_keys_sql """
  SELECT storage_key FROM media_items
  WHERE storage_key IS NOT NULL AND image_backend IS NULL AND storage_profile_id IS NULL
  UNION
  SELECT v.value ->> 'key'
  FROM media_items m
  CROSS JOIN LATERAL jsonb_each(
    CASE WHEN jsonb_typeof(m.variants) = 'object' THEN m.variants ELSE '{}'::jsonb END
  ) AS v
  WHERE v.value ->> 'key' IS NOT NULL AND m.image_backend IS NULL AND m.storage_profile_id IS NULL
  UNION
  SELECT storage_key FROM form_files
  -- An unlinked row may name a file never stored, or one just deleted.
  WHERE storage_profile_id IS NULL AND form_submission_id IS NOT NULL
  """

  @check_concurrency 8
  @check_timeout :timer.seconds(30)

  @typedoc """
  What `check_files/0` found: keys whose file is definitely absent, and keys
  that couldn't be checked (a timeout, a `5xx`, a `403`) with the reason.
  """
  @type file_check :: %{missing: [String.t()], unchecked: [{String.t(), term()}]}

  @doc """
  Checks that every file in the operator's store that the connected database
  references is actually there (#2155).

  A golden snapshot whose rows point at files the store doesn't have restores
  broken images on every reset, and nothing else notices: the restore succeeds
  and the media library just shows blanks. `KilnCMS.Demo.capture_golden!/1`
  refuses to capture such a snapshot and each reset logs what is missing.

  Reads one byte of each file, public side then private (a key doesn't record
  which side it was written to). Only a definite "not found"
  (`KilnCMS.Storage.not_found?/1`) counts as missing; any other failure is
  `unchecked`, never missing, so an unreachable store can't be mistaken for an
  empty one. Keys are sorted.
  """
  @spec check_files() :: {:ok, file_check()} | {:error, term()}
  def check_files do
    with {:ok, keys} <- operator_keys() do
      adapter = Storage.adapter()

      results =
        keys
        |> Task.async_stream(&{&1, probe_both(adapter, &1)},
          max_concurrency: @check_concurrency,
          timeout: @check_timeout,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.zip(keys)
        |> Enum.map(fn
          {{:ok, result}, _key} -> result
          {{:exit, :timeout}, key} -> {key, {:unchecked, :timeout}}
          {{:exit, reason}, key} -> {key, {:unchecked, reason}}
        end)

      {:ok,
       %{
         missing: for({key, :missing} <- results, do: key),
         unchecked: for({key, {:unchecked, reason}} <- results, do: {key, reason})
       }}
    end
  end

  defp operator_keys do
    case Repo.query(@operator_keys_sql, []) do
      {:ok, %{rows: rows}} -> {:ok, rows |> Enum.map(fn [key] -> key end) |> Enum.sort()}
      {:error, error} -> {:error, error}
    end
  rescue
    error -> {:error, error}
  end

  defp probe_both(adapter, key) do
    case probe(&adapter.fetch_range/3, key) do
      :missing ->
        if adapter.private_available?(),
          do: probe(&adapter.fetch_private_range/3, key),
          else: :missing

      other ->
        other
    end
  end

  # One byte is enough to know the file is there. An empty file answers "range
  # not satisfiable" — it exists, so it isn't missing.
  defp probe(fetch_range, key) do
    case fetch_range.(key, 0, 0) do
      {:ok, _range} ->
        :found

      {:error, {:range_not_satisfiable, _total}} ->
        :found

      {:error, :range_not_satisfiable} ->
        :found

      {:error, reason} ->
        if Storage.not_found?(reason),
          do: :missing,
          else: {:unchecked, Storage.strip_error(reason)}
    end
  rescue
    error -> {:unchecked, Exception.message(error)}
  end

  @doc """
  Records `key` for deletion at the next reset instead of deleting it. Always
  `:ok` — see the moduledoc for why nothing is deleted now.

  A failure to record is logged and swallowed: the cost is one leaked file,
  and failing the caller would fail an editor's delete over bookkeeping.
  """
  # sobelow_skip ["Traversal.FileModule"]
  @spec defer(String.t()) :: :ok
  def defer(key) when is_binary(key) do
    if String.contains?(key, "\n") do
      Logger.warning("Demo mode: not recording a storage key containing a newline")
    else
      path = log_path()

      with :ok <- File.mkdir_p(Path.dirname(path)),
           :ok <- File.write(path, key <> "\n", [:append]) do
        :ok
      else
        {:error, reason} ->
          Logger.warning("Demo mode: couldn't record a deferred delete (#{inspect(reason)})")
      end
    end

    :ok
  end

  @doc """
  Deletes the demo's own files after a restore. See the moduledoc for the set
  arithmetic.

  The deferred log is moved aside before it is read, so a delete deferred while
  this runs lands in a fresh log for the next reset rather than being lost.

  Returns `%{deleted: n, failed: n}`; a file that could not be deleted is
  logged and counted, never raised — the restore it follows has already
  committed.
  """
  # sobelow_skip ["Traversal.FileModule"]
  @spec reap(MapSet.t(String.t()), MapSet.t(String.t())) :: %{
          deleted: non_neg_integer(),
          failed: non_neg_integer()
        }
  def reap(dirty_keys, golden_keys) do
    candidates =
      dirty_keys
      |> MapSet.union(MapSet.new(take_deferred()))
      |> MapSet.difference(golden_keys)

    Enum.reduce(candidates, %{deleted: 0, failed: 0}, fn key, acc ->
      if delete_everywhere(key) == :ok,
        do: %{acc | deleted: acc.deleted + 1},
        else: %{acc | failed: acc.failed + 1}
    end)
  end

  @doc "Where deferred deletes are logged — beside the golden snapshot."
  @spec log_path() :: Path.t()
  def log_path, do: Path.join(KilnCMS.Demo.dir(), @log)

  # sobelow_skip ["Traversal.FileModule"]
  defp take_deferred do
    path = log_path()
    taken = path <> ".reaping"

    case File.rename(path, taken) do
      :ok ->
        keys =
          case File.read(taken) do
            {:ok, body} -> String.split(body, "\n", trim: true)
            {:error, _} -> []
          end

        File.rm(taken)
        keys

      {:error, _nothing_deferred} ->
        []
    end
  end

  # The adapter directly: `Storage.delete/1` is the deferring wrapper this
  # module exists to replace. Public and private both, because a key doesn't
  # record which side it was written to (a quarantined A/V upload is private
  # until promoted), and deleting an absent object is `:ok` on both adapters.
  defp delete_everywhere(key) do
    adapter = Storage.adapter()

    results =
      if adapter.private_available?(),
        do: [adapter.delete(key), adapter.delete_private(key)],
        else: [adapter.delete(key)]

    case Enum.reject(results, &(&1 == :ok)) do
      [] ->
        :ok

      errors ->
        Logger.warning("Demo reset couldn't delete #{key}: #{inspect(errors)}")
        :error
    end
  end
end
