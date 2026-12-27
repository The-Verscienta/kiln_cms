defmodule KilnCMS.Storage.LocalVolume do
  @moduledoc """
  Whether the Local adapter's directories are the volumes Kiln stored its files
  in, or the bare mount points left when a volume isn't mounted (#4024, #4021).

  Each directory an operator has set (`:root`, `:private_root`) holds a
  `.kiln-volume` file with a random id, and `KilnCMS.CMS.StorageMarker` the id
  expected there. `status/1` compares them.

  ## Statuses

    * `:marked`: the directory holds the expected marker, or it proved to be
      the volume (below) and has been given one again;
    * `:away`: a marker is expected, and neither it nor the files are there.
      Nothing may be stored in it: `KilnCMS.Storage.store/3` refuses, so no
      file disappears behind the volume when it is mounted again;
    * `:unmarked`: no marker is expected yet, so nothing is known. Uploads are
      accepted. Also always the answer for the release's own
      `priv/uploads`, which every upgrade replaces, and is never marked;
    * `:unknown`: the database couldn't say.

  ## What is marked, and when

  Only a **mounted volume**: a directory on another file system than the
  release and `/`. A plain directory can't be unmounted, and one in a container
  without a volume is empty after every deploy, which must not stop uploads. It
  also means that a bare mount point, as a rule, is never marked.

  `establish/1` marks a volume for the first time, when the files the media
  library and the form entries expect in it are there: more than half of the
  oldest 5 and of the newest 5. A mount point with files from before its volume was added has only
  old ones, and one that was written to during an outage only new ones. With no
  file expected, it takes a volume that also holds the other directory, marked.

  A marker that is missing proves nothing by itself: a copy made with `cp *`
  leaves dotfiles behind. So `status/1` marks a volume again when half of the
  newest 5 files are there. With no file expected, the other directory has to
  prove the volume, unless nothing is expected there either: a mount point can
  itself be on a mounted volume, and then looks like one. The newest, because from the
  first marker on Kiln stores nothing in a directory that isn't the marked one,
  while old files may lie under the mount point as well.

  The directory's own id wins: the row follows the directory that was proven,
  so two nodes that mark one volume at once settle on the id whose file was
  created first. `since/1` says when that was: a file stored earlier may be
  somewhere else.

  Nothing is written inside a transaction. The row would stay locked until a
  copy of any size is over, and every other node's upload with it. The status is
  the same.

  The public marker can be fetched at `/uploads/.kiln-volume`. Its id is random
  and used for nothing else.
  """

  alias KilnCMS.{CMS, Media, Repo, Storage}
  alias KilnCMS.Storage.Local

  import Ecto.Query, only: [from: 2]

  require Logger

  @store inspect(Local)
  @sample 5

  @type copy :: :public | :private
  @type status :: :marked | :away | :unmarked | :unknown

  @doc "What the `copy` directory is: see the moduledoc. May mark a volume again."
  @spec status(copy()) :: status()
  def status(copy) do
    checked(copy, fn
      nil -> :unmarked
      %{marker: marker} -> check(copy, marker, Local.read_marker(copy))
    end)
  end

  @doc "`status/1`, after marking a volume that has no marker yet and proves to be ours."
  @spec establish(copy()) :: status()
  def establish(copy) do
    checked(copy, fn
      nil ->
        if Local.on_volume?(copy) and first_proof?(copy) and not Repo.in_transaction?() do
          mark(copy)
        else
          :unmarked
        end

      %{marker: marker} ->
        check(copy, marker, Local.read_marker(copy))
    end)
  end

  @doc "`establish/1` for both directories, logging one that is away. For a scheduled job."
  @spec establish_all() :: :ok
  def establish_all do
    for Local <- [Storage.adapter()], copy <- [:public, :private] do
      if establish(copy) == :away,
        do: Logger.error("Media storage: #{describe_away(copy)}")
    end

    :ok
  end

  @doc """
  Whether a file may be stored in the `copy` directory. Logs a refusal, which
  the person uploading only sees as a file that couldn't be stored.

  Not refused when the database couldn't say: nothing shows that the volume is
  away, and the upload's row has to go to the same database next.
  """
  @spec writable(copy()) :: :ok | {:error, :volume_away}
  def writable(copy) do
    case status(copy) do
      :away ->
        Logger.error("Refused to store a file: #{describe_away(copy)}")
        {:error, :volume_away}

      _other ->
        :ok
    end
  end

  @doc """
  When the `copy` directory's marker was last recorded: a file stored before
  that may be in another directory. `nil` with no answer, or unless the
  directory holds that very marker: `status/1` says `:marked` on the files'
  word too, when the marker couldn't be written.
  """
  @spec since(copy()) :: DateTime.t() | nil
  def since(copy) do
    with {:ok, %{marker: id, updated_at: since}} <- expected(copy),
         {:ok, ^id} <- Local.read_marker(copy) do
      since
    else
      _none_or_unknown -> nil
    end
  end

  @doc "What an operator should do about an `:away` directory, for a log line."
  @spec describe_away(copy()) :: String.t()
  def describe_away(copy) do
    "the #{copy} media directory is not the volume Kiln stored its files in (its marker and " <>
      "newest files are missing), as when that volume isn't mounted. Mount it. If its files " <>
      "are gone for good, run: " <>
      "bin/kiln_cms rpc 'KilnCMS.Release.trust_media_storage(:#{copy})'"
  end

  @doc """
  Takes the `copy` directory as it is, whatever is in it, for an operator whose
  files are gone for good (`KilnCMS.Release.trust_media_storage/1`): a volume is
  given a new marker, and for any other directory none is expected any more.
  """
  @spec trust(copy()) :: :ok | {:error, term()}
  def trust(copy) do
    if Local.own_dir?(copy) and Local.on_volume?(copy), do: adopt(copy), else: forget(copy)
  end

  defp forget(copy) do
    case expected(copy) do
      {:ok, nil} -> :ok
      {:ok, row} -> CMS.forget_storage_marker(row, actor: Media.system())
      {:error, _error} = error -> error
    end
  end

  defp checked(copy, fun) do
    with true <- Local.own_dir?(copy),
         {:ok, row} <- expected(copy) do
      fun.(row)
    else
      false -> :unmarked
      {:error, error} -> unknown(copy, error)
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> unknown(copy, error)
  end

  defp check(_copy, id, {:ok, id}), do: :marked

  defp check(copy, _expected, _marker) do
    volume? = Local.on_volume?(copy)

    case share_there(copy, :desc) do
      # Moved, marker left behind; or an empty mount point.
      nil -> if volume? and other_agrees?(copy), do: mark(copy), else: :away
      share when share < 0.5 -> :away
      _proven -> if volume?, do: mark(copy), else: :unmarked
    end
  end

  defp expected(copy),
    do: CMS.get_storage_marker(@store, copy, actor: Media.system(), authorize_with: :error)

  defp unknown(copy, error) do
    Logger.error(
      "Could not check which volume the #{copy} media directory is: #{Exception.message(error)}"
    )

    :unknown
  end

  # ── Proof ──────────────────────────────────────────────────────────────────

  defp first_proof?(copy) do
    case share_there(copy, :desc) do
      nil -> beside_the_other?(copy)
      share -> share > 0.5 and share_there(copy, :asc) > 0.5
    end
  end

  # How much of the sample is there; `nil` when no file is expected.
  defp share_there(copy, direction) do
    case keys(copy, direction) do
      [] -> nil
      keys -> Enum.count(keys, &Local.holds?(copy, &1)) / length(keys)
    end
  end

  # The rows that say their file is in this directory. Asks the table directly,
  # as `KilnCMS.Media.StoreProbe` does: every site's rows, since they share the
  # directory, and trashed ones, which keep their files. Only keys, which are
  # looked for on disk and go nowhere else.
  defp keys(copy, direction) do
    (media_keys(copy, direction) ++ form_file_keys(copy, direction))
    |> Enum.sort_by(fn {inserted_at, _key} -> inserted_at end, {direction, NaiveDateTime})
    |> Enum.take(@sample)
    |> Enum.map(fn {_inserted_at, key} -> key end)
  end

  defp media_keys(copy, direction) do
    private? = copy == :private

    Repo.all(
      from(m in "media_items",
        where:
          not is_nil(m.storage_key) and is_nil(m.storage_profile_id) and
            is_nil(m.image_backend) and (m.quarantined or m.audience != "public") == ^private?,
        order_by: [{^direction, m.inserted_at}, {^direction, m.id}],
        limit: @sample,
        select: {m.inserted_at, m.storage_key}
      )
    )
  end

  # Files attached to form entries are all private (part of #2263). Only those
  # of an entry: any other row may name a file that was never stored, or that
  # is being deleted.
  defp form_file_keys(:public, _direction), do: []

  defp form_file_keys(:private, direction) do
    Repo.all(
      from(f in "form_files",
        where: not is_nil(f.form_submission_id) and is_nil(f.storage_profile_id),
        order_by: [{^direction, f.inserted_at}, {^direction, f.id}],
        limit: @sample,
        select: {f.inserted_at, f.storage_key}
      )
    )
  end

  defp beside_the_other?(copy) do
    other = other(copy)

    with {:ok, %{marker: id}} <- expected(other),
         {:ok, ^id} <- Local.read_marker(other) do
      same_volume?(copy, other)
    else
      _not_known -> false
    end
  end

  # For a directory whose marker is missing and where no file is expected. The
  # other one moved with it, so its marker may be missing as well.
  defp other_agrees?(copy) do
    other = other(copy)

    case share_there(other, :desc) do
      nil -> true
      share -> beside_the_other?(copy) or (share >= 0.5 and same_volume?(copy, other))
    end
  end

  defp other(:private), do: :public
  defp other(:public), do: :private

  defp same_volume?(copy, other) do
    with true <- Local.own_dir?(other),
         {:ok, %{major_device: device}} <- File.stat(Local.dir(other)),
         {:ok, %{major_device: ^device}} <- File.stat(Local.dir(copy)) do
      true
    else
      _not_the_same -> false
    end
  end

  # ── Marking ────────────────────────────────────────────────────────────────

  # Best effort: the files are proof enough for this call, and the next one
  # tries again.
  defp mark(copy) do
    with false <- Repo.in_transaction?(),
         {:error, reason} <- adopt(copy) do
      Logger.warning("Could not mark the #{copy} media directory: #{inspect(reason)}")
    end

    :marked
  end

  # The file first: a row without its file would refuse uploads.
  defp adopt(copy) do
    with {:ok, id} <- Local.ensure_marker(copy),
         {:ok, _row} <- CMS.record_storage_marker(@store, copy, id, actor: Media.system()) do
      :ok
    end
  end
end
