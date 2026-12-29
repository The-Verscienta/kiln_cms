defmodule KilnCMS.CMS.Changes.LockMediaRow do
  @moduledoc """
  Locks the `KilnCMS.CMS.MediaItem` row an action writes, and puts what it
  holds *now* on `changeset.data`.

  A media write often starts from a record read a while ago: a background job
  read it before minutes of ffmpeg, an editor's drawer when it was opened. An
  action that decides something from the row (whether it is public, which files
  it names) has to decide it from the committed row, and nothing may change the
  answer before the write lands.

  Because the current values end up on `changeset.data`, a later
  `force_change_attribute/3` is compared with the row rather than with the
  caller's copy, and the record the action returns is the row as written.
  Whatever else the caller had loaded on its record stays.

  A row that is gone is left to the write itself, which reports a
  `StaleRecord`.
  """
  use Ash.Resource.Change

  import Ecto.Query, only: [from: 2, lock: 2]

  alias KilnCMS.CMS.MediaItem
  alias KilnCMS.Repo

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case lock(changeset) do
        {:ok, locked} -> locked
        :gone -> changeset
      end
    end)
  end

  @doc """
  `changeset` with the row's current values on its data, the row locked until
  the transaction ends. `:gone` when there is no such row.

  `FOR NO KEY UPDATE`, as `Changes.FoldWorkingCopy`: it holds off every other
  write of the row, and not the foreign key check of a row pointing at it.
  """
  @spec lock(Ash.Changeset.t()) :: {:ok, Ash.Changeset.t()} | :gone
  def lock(changeset),
    do: changeset.data |> locked_query() |> put_current(changeset)

  @doc "As `lock/1`, without taking the lock."
  @spec reload(Ash.Changeset.t()) :: {:ok, Ash.Changeset.t()} | :gone
  def reload(changeset), do: changeset.data |> row_query() |> put_current(changeset)

  @doc """
  `item`'s row as it stands once no write of it is in flight, or `nil` when it
  is gone. For a caller whose own write failed and who has to know whether it
  landed after all: a connection lost at the commit reports an error either
  way, and taking the lock waits for that commit to finish.

  Runs where a write has just failed, so the database may still be unreachable:
  that is an `{:error, _}`, not a second raise in place of the first.
  """
  @spec current(struct()) :: {:ok, struct() | nil} | {:error, Exception.t()}
  def current(item) do
    {:ok, item |> locked_query() |> Repo.one()}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  @doc """
  As `current/1`, for a caller that knows the row by its id alone and has to
  tell a row that is gone from one that is another site's: the row `id` of
  whichever site, locked, or `nil`.

  For `KilnCMS.Media.PublicCopyRemoval`, whose job arguments name the site:
  read through `current/1`, arguments that named the wrong one would look like
  an item that was purged. It compares the row's site with them and refuses a
  row that differs, so nothing of another site's is acted on or returned.
  """
  @spec current_in_any_site(Ash.UUID.t()) :: {:ok, struct() | nil} | {:error, Exception.t()}
  def current_in_any_site(id) do
    {:ok, from(m in MediaItem, where: m.id == ^id) |> lock("FOR NO KEY UPDATE") |> Repo.one()}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  defp locked_query(item), do: item |> row_query() |> lock("FOR NO KEY UPDATE")

  # The table directly, as `Media.AVStripWorker` asks whether a row is left:
  # `:read` hides a trashed row, which the pipeline still writes to and a purge
  # starts from, and `:trashed` is the admin's. The caller was already
  # authorized for this very write of this very row, in its own site, and
  # nothing read leaves the changeset except as the write's own result.
  defp row_query(%{id: id, org_id: org_id}),
    do: from(m in MediaItem, where: m.id == ^id and m.org_id == ^org_id)

  defp put_current(query, changeset) do
    case Repo.one(query) do
      nil ->
        :gone

      row ->
        attributes = MediaItem |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)
        {:ok, %{changeset | data: struct!(changeset.data, Map.take(row, attributes))}}
    end
  end
end
