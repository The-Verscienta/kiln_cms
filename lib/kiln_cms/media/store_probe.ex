defmodule KilnCMS.Media.StoreProbe do
  @moduledoc """
  Asks a media item's store for one byte of the item's original, to tell a
  store that is away from one that answers (#3295, #3990).

  For the jobs that act on many items at once: `KilnCMS.Media.DeriveSweepWorker`,
  which enqueues nothing for a store that is away, and
  `KilnCMS.Media.QuarantineReaper`, which deletes nothing from one.

  And for the callers that copy a file to an item's other store and then delete
  the original (#4020, #4024): `public_dir_ready/1` and `private_dir_ready/1`
  before the copy is stored, and `confirm_copy/4` after.

  `check/2` also takes the files attached to form entries (`KilnCMS.CMS.FormFile`),
  which are always private.
  """

  alias KilnCMS.{Media, Storage}
  alias KilnCMS.Storage.{Local, LocalVolume}

  import Ecto.Query, only: [from: 2]

  @timeout_ms 10_000
  @concurrency 10

  @typedoc """
    * `:present`: the store has the file;
    * `:gone`: the store is there and doesn't have it
      (`KilnCMS.Storage.missing/3` answers `:object`);
    * `{:unsure, reason}`: something answered, but not whether the file is
      there: an S3 `403`, or a `404` that doesn't say what is missing, which a
      proxy in front of a store that is away sends too;
    * `{:unreachable, reason}`: the store didn't answer, or isn't there;
    * `:not_probed`: the file is in an image backend, where one byte would mean
      fetching the whole image.

  `reason` is for a log line. It never holds the store's response body.
  """
  @type verdict ::
          :present
          | :gone
          | :not_probed
          | {:unsure, String.t()}
          | {:unreachable, String.t()}

  @typedoc "What tells one store, and one of its two copies, from another."
  @type store :: {Ash.UUID.t() | nil, String.t() | nil, boolean()}

  @doc "The store `item`'s original is in. `private?` too: the two copies are in different buckets."
  @spec store_of(struct()) :: store()
  def store_of(item),
    do: {item.storage_profile_id, item.image_backend, Media.private_original?(item)}

  @doc "Which copy of `item` is its original."
  @spec copy(struct()) :: :public | :private
  def copy(item) do
    if is_struct(item, KilnCMS.CMS.FormFile) or Media.private_original?(item),
      do: :private,
      else: :public
  end

  @doc """
  The verdict on each of `items`, in order, asked at the same time. One that
  takes longer than `timeout_ms` is killed and `:unreachable`.
  """
  @spec check([struct()], pos_integer()) :: [{struct(), verdict()}]
  def check(items, timeout_ms \\ @timeout_ms) do
    KilnCMS.TaskSupervisor
    |> Task.Supervisor.async_stream_nolink(items, &read/1,
      max_concurrency: @concurrency,
      timeout: timeout_ms,
      on_timeout: :kill_task
    )
    |> Enum.zip_with(items, fn result, item -> {item, verdict(result, item)} end)
  end

  @doc """
  Whether a public copy of `item` may be stored: `{:error, :public_volume_away}`
  when the Local adapter's public directory isn't the volume Kiln marked
  (`KilnCMS.Storage.LocalVolume`), or nobody can say. A file stored there
  disappears behind the volume once it is back.

  With no marker recorded, a directory that looks like the mount point of a
  volume that isn't mounted is refused too (#4020). A new installation's
  directory is empty as well, and rightly. What tells them
  apart is the media library: with the directory empty, another row that says
  its file is in there means the files are elsewhere. Rows of every site count,
  as they share the directory, and trashed ones, which keep their files.

  Always `:ok` for an object store: it answers a store itself, or doesn't.
  """
  @spec public_dir_ready(map()) :: :ok | {:error, :public_volume_away}
  def public_dir_ready(item) do
    if on_local?(item) and not public_dir_ready?(item),
      do: {:error, :public_volume_away},
      else: :ok
  end

  defp public_dir_ready?(item) do
    case LocalVolume.status(:public) do
      :marked -> true
      :unmarked -> Local.holds_files?(:public) or not public_file_expected?(item)
      _away_or_unknown -> false
    end
  end

  @doc """
  `public_dir_ready/1` for a private copy, before the public original goes. A
  directory with no marker recorded is taken as it is.
  """
  @spec private_dir_ready(struct()) :: :ok | {:error, :private_volume_away}
  def private_dir_ready(item) do
    if on_local?(item) and LocalVolume.status(:private) in [:away, :unknown],
      do: {:error, :private_volume_away},
      else: :ok
  end

  defp on_local?(item),
    do:
      is_nil(item.storage_profile_id) and is_nil(item.image_backend) and
        Storage.adapter() == Local

  # Asks the table directly, as `AVStripWorker` does for a key: every site's
  # rows, the trash included, and only whether there is one.
  defp public_file_expected?(item) do
    KilnCMS.Repo.exists?(
      from(m in "media_items",
        where:
          m.id != type(^item.id, :binary_id) and not is_nil(m.storage_key) and
            m.audience == "public" and not m.quarantined and
            is_nil(m.storage_profile_id) and is_nil(m.image_backend)
      )
    )
  end

  @doc """
  Reads the `copy` of `item` just stored at `key` back, one byte of it, and
  compares its size with `size`, the bytes that were sent. The original may
  only be deleted after an `:ok`.
  """
  @spec confirm_copy(struct(), String.t(), non_neg_integer(), :public | :private) ::
          :ok | {:error, {:unconfirmed_copy, term()}}
  def confirm_copy(item, key, size, copy) do
    read =
      if copy == :private,
        do: Storage.fetch_private_range(key, 0, 0, item),
        else: Storage.fetch_range(key, 0, 0, item)

    case read do
      {:ok, %{total: ^size}} -> :ok
      {:error, {:range_not_satisfiable, 0}} when size == 0 -> :ok
      {:ok, %{total: total}} -> {:error, {:unconfirmed_copy, {:wrong_size, total}}}
      {:error, reason} -> {:error, {:unconfirmed_copy, reason}}
    end
  end

  defp read(%{image_backend: name}) when is_binary(name), do: :not_probed

  defp read(item) do
    if copy(item) == :private,
      do: Storage.fetch_private_range(item.storage_key, 0, 0, item),
      else: Storage.fetch_range(item.storage_key, 0, 0, item)
  end

  defp verdict({:exit, :timeout}, _item), do: {:unreachable, "timeout"}
  defp verdict({:exit, _reason}, _item), do: {:unreachable, "crashed"}
  defp verdict({:ok, :not_probed}, _item), do: :not_probed
  defp verdict({:ok, {:ok, _range}}, _item), do: :present

  defp verdict({:ok, {:error, reason}}, item) do
    case Storage.missing(reason, item, copy(item)) do
      :object -> :gone
      :store -> {:unreachable, "no such bucket, or an empty directory"}
      :unclear -> {:unsure, "a 404 that doesn't say what is missing"}
      nil -> refusal(reason)
    end
  end

  # An answer about the one object is still an answer from the store. The
  # status alone is logged, never the store's response body.
  defp refusal({:http_error, status, _response}) when status >= 500 or status == 429,
    do: {:unreachable, "HTTP #{status}"}

  defp refusal({:http_error, status, _response}), do: {:unsure, "HTTP #{status}"}
  # An empty file has no first byte.
  defp refusal({:range_not_satisfiable, _total}), do: :present
  defp refusal(:range_not_satisfiable), do: :present
  defp refusal({:no_content_range, _first}), do: {:unsure, "no content-range"}
  defp refusal(:invalid_key), do: {:unsure, "invalid key"}
  defp refusal(reason), do: {:unreachable, inspect(Storage.strip_error(reason))}
end
