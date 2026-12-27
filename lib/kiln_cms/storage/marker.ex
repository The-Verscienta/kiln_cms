defmodule KilnCMS.Storage.Marker do
  @moduledoc """
  Whether a held upload's private store is the one Kiln put it in (#4021), or
  that of a file attached to a form entry (`KilnCMS.Forms.FileSweepWorker`).

  A private bucket setting that names another bucket, if that bucket exists,
  answers "no such file" like the right one does. So before
  `KilnCMS.Media.QuarantineReaper` believes that a held upload's file is gone,
  it asks `confirm/1` whether the store is known.

  The Local adapter's directories are `KilnCMS.Storage.LocalVolume`'s. Any other
  store holds a small object, `kiln-store-marker`, with a random id, and
  `KilnCMS.CMS.StorageMarker` the id expected there. `seen/1` writes both once,
  after a held file has been read from the store, or a file attached to a form
  entry was stored in it (part of #2263). They are never written again:
  after a change of bucket, new uploads land in the new one, and would prove it.
  A file read from a store that doesn't show the marker (it has none or another,
  or refuses the read) instead moves the time the marker
  was recorded: uploads from until then may be in either store, so none of them
  is taken for gone once the setting is right again.
  An operator who moved on purpose says so with
  `KilnCMS.Release.trust_media_storage/1`.
  """

  alias KilnCMS.{CMS, Media, Storage}
  alias KilnCMS.Storage.{Local, LocalVolume}

  require Logger

  @key "kiln-store-marker"
  @timeout_ms 10_000

  @doc "The marker object's key."
  @spec key() :: String.t()
  def key, do: @key

  @doc """
  Notes that `item`'s file was just read from its private store, or stored there. Marks the
  store if it has no marker yet. Never fails its caller.
  """
  @spec seen(struct()) :: :ok
  def seen(item) do
    if local?(item) do
      LocalVolume.establish(:private)
    else
      case expected(item) do
        {:ok, nil} -> establish(item)
        {:ok, row} -> note_another(item, row)
        _no_answer -> :ok
      end
    end

    :ok
  rescue
    error ->
      Logger.warning("Could not mark #{describe(item)}: #{Exception.message(error)}")
      :ok
  end

  @doc """
  Whether `item`'s private store is the one Kiln knows: `{:ok, since}`, for a
  file stored after `since`; `:no_marker` for the release's own directory,
  which never has one; or `{:unsure, why}`, for a log line about several items.
  """
  @spec confirm(struct()) :: {:ok, DateTime.t()} | :no_marker | {:unsure, String.t()}
  def confirm(item) do
    cond do
      not local?(item) -> confirm_store(item)
      not Local.own_dir?(:private) -> :no_marker
      not Local.on_volume?(:private) -> {:unsure, never_marked()}
      LocalVolume.status(:private) != :marked -> {:unsure, unconfirmed()}
      since = LocalVolume.since(:private) -> {:ok, since}
      true -> {:unsure, unconfirmed()}
    end
  end

  @doc """
  Takes the operator's private store as the one Kiln should know from now on:
  the next held upload read from it marks it.
  """
  @spec forget() :: :ok | {:error, term()}
  def forget do
    case expected(nil) do
      {:ok, nil} -> :ok
      {:ok, row} -> CMS.forget_storage_marker(row, actor: Media.system())
      {:error, _error} = error -> error
    end
  end

  # ── Marking ────────────────────────────────────────────────────────────────

  # The first row stays. Two jobs that write at once: the one whose row is
  # refused puts the other's id back.
  defp establish(item) do
    with {:ok, id} <- read_or_write(item),
         {:error, _taken} <-
           CMS.establish_storage_marker(store(item), :private, id, actor: Media.system()),
         {:ok, %{marker: theirs}} when theirs != id <- expected(item) do
      write(item, theirs)
    end
  end

  # The same id with a new time (the moduledoc). Also when the read is refused:
  # a wrong bucket answers a missing marker with a 403 to credentials without
  # `s3:ListBucket`. A passing error in the right one only makes the reaper keep
  # more.
  defp note_another(item, %{store: store, marker: id}) do
    case read(item) do
      {:ok, ^id} -> :ok
      _not_shown -> CMS.record_storage_marker(store, :private, id, actor: Media.system())
    end
  end

  # An id already there is kept: another installation, or this one before its
  # database was restored, may expect it. So nothing is written unless the
  # store says for certain that there is none.
  defp read_or_write(item) do
    case read(item) do
      :none ->
        id = Ecto.UUID.generate()
        with :ok <- write(item, id), do: {:ok, id}

      other ->
        other
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp write(item, id) do
    path = Path.join(System.tmp_dir!(), "kiln-marker-#{Ecto.UUID.generate()}")

    try do
      with :ok <- File.write(path, id),
           {:ok, _key} <- Storage.store_private(@key, path, item),
           do: :ok
    after
      File.rm(path)
    end
  end

  defp read(item) do
    case Storage.fetch_private(@key, item) do
      {:ok, text} ->
        with :error <- text |> String.trim() |> Ecto.UUID.cast(), do: {:unsure, "unreadable"}

      {:error, reason} ->
        if Storage.missing(reason, item, :private) == :object,
          do: :none,
          else: {:unsure, "no clear answer"}
    end
  end

  # ── Confirming ─────────────────────────────────────────────────────────────

  defp confirm_store(item) do
    with {:ok, %{marker: id, updated_at: since}} <- expected(item),
         {:ok, ^id} <- read_in_time(item) do
      {:ok, since}
    else
      {:ok, nil} ->
        {:unsure, unconfirmed()}

      {:ok, _another} ->
        {:unsure, moved()}

      :none ->
        {:unsure, moved()}

      _error_or_unsure ->
        {:unsure,
         "their files are not there, and the store would not say whether it is the one Kiln knows"}
    end
  end

  defp read_in_time(item) do
    task = Task.Supervisor.async_nolink(KilnCMS.TaskSupervisor, fn -> read(item) end)

    case Task.yield(task, @timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> answer
      _timeout_or_crash -> {:unsure, "timeout"}
    end
  end

  defp unconfirmed do
    "their files are not there, and Kiln has not confirmed yet that this is the store it put " <>
      "them in. If the files are gone for good, delete the items by hand"
  end

  defp never_marked do
    "their files are not there, and Kiln can't tell whether they ever were, because the private " <>
      "media directory is not on a mounted volume. If one belongs there, mount it. If the files " <>
      "are gone for good, delete the items by hand"
  end

  defp moved do
    "their files are not there, and neither is the marker Kiln left in the store it put them " <>
      "in, as when the private bucket setting names another bucket. If you moved to this " <>
      "one without them, delete the items by hand"
  end

  # ── The store ──────────────────────────────────────────────────────────────

  defp local?(%{storage_profile_id: id}) when is_binary(id), do: false
  defp local?(_operators), do: Storage.adapter() == Local

  defp store(%{storage_profile_id: id}) when is_binary(id), do: "profile:#{id}"
  defp store(_operators), do: inspect(Storage.adapter())

  defp expected(item),
    do:
      CMS.get_storage_marker(store(item), :private, actor: Media.system(), authorize_with: :error)

  defp describe(item), do: Storage.describe(item, :private)
end
