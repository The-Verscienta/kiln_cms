defmodule KilnCMS.Media.VariantFiles do
  @moduledoc """
  A `KilnCMS.CMS.MediaItem`'s stored files, kept in step with its row: records
  the ones a job derived, and deletes the ones nothing names any more (what its
  `variants` map listed, or an original that moved between public and private
  storage).

  These deletes follow a write that has already happened, so a store that
  refuses one does not fail anything. No row names the file any more and
  nothing retries the delete, so it is logged with the key and the item for an
  operator to act on. The one delete that is retried is of the public files of
  an item that was restricted to an audience, which stay reachable until they
  are gone: `KilnCMS.Media.PublicCopyRemoval`. A job that ends between storing a file and recording it
  without the chance to clean up, because its node is killed or because it is
  stopped by its timeout, leaves one no row names, and nothing logs that.
  """

  require Logger

  alias KilnCMS.CMS.Changes.LockMediaRow
  alias KilnCMS.Storage

  @doc """
  Runs `write`, the update that lists the files a media job `stored` (a
  `variants` map) on `item`, and then deletes the ones no row names: each of
  `stored` that the row does not list, and each `item` listed before that the
  write replaced.

  The action behind `write` decides whether the item may list them: one gated,
  purged or given a newer request while the job ran may not. A write that fails,
  by returning an error or by raising, still fails here; its files go too,
  unless the row lists them after all, which a connection lost at the commit can
  leave behind it.
  """
  @spec record(struct(), map(), (-> {:ok, struct()} | {:error, term()})) ::
          {:ok, struct()} | {:error, term()}
  def record(item, stored, write) do
    case write.() do
      {:ok, written} ->
        delete_unlisted(stored, written.variants, item)
        delete_unlisted(item.variants, written.variants, item)
        {:ok, written}

      {:error, error} ->
        delete_unrecorded(stored, item)
        {:error, error}
    end
  catch
    kind, reason ->
      delete_unrecorded(stored, item)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp delete_unrecorded(stored, item) do
    with [_ | _] = keys <- keys(stored) do
      case LockMediaRow.current(item) do
        {:ok, nil} ->
          delete_unlisted(stored, %{}, item)

        {:ok, row} ->
          delete_unlisted(stored, row.variants, item)
          # If the write landed after all, what it replaced is left to delete.
          delete_unlisted(item.variants, row.variants, item)

        {:error, reason} ->
          Logger.warning(
            "Media #{item.id}: recording its derived files failed, and whether its row lists " <>
              "them could not be checked (#{Exception.message(reason)}). Any it does not " <>
              "list stays in #{Storage.describe(item, :public)} until deleted by hand: " <>
              Enum.join(keys, ", ")
          )
      end
    end

    :ok
  end

  @doc """
  Stores the derived file at `path` under the new public `key`, in `site`,
  which is `item`'s own store.

  A store that reports an error, or raises, may have the file all the same (a
  timeout after the last byte), and no row is going to name it, so it is
  deleted.
  """
  @spec store(String.t(), Path.t(), struct(), term()) :: :ok | {:error, term()}
  def store(key, path, item, site) do
    case Storage.store(key, path, site) do
      {:ok, ^key} ->
        :ok

      {:error, reason} ->
        delete(key, :public, item)
        {:error, reason}
    end
  catch
    kind, reason ->
      delete(key, :public, item)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc """
  Deletes the public files `variants` names and `listed` does not, from
  `item`'s own store.

  Tolerant of a malformed or absent map: `variants` is a plain `:map`
  attribute, and a cleanup is the wrong place to raise. An entry with no
  `"key"` (one an image backend renders from a URL) has no file.
  """
  @spec delete_unlisted(term(), term(), struct()) :: :ok
  def delete_unlisted(variants, listed, item) do
    kept = listed |> keys() |> MapSet.new()

    for key <- keys(variants), not MapSet.member?(kept, key), do: delete(key, :public, item)

    :ok
  end

  @doc "Deletes the file at `key` in `item`'s public or private storage."
  @spec delete(String.t(), :public | :private, struct()) :: :ok
  def delete(key, visibility, item) do
    case remove(key, visibility, item) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Media #{item.id}: the file #{key} in #{Storage.describe(item, visibility)} is no longer used " <>
            "but could not be deleted (#{inspect(Storage.strip_error(reason))}). It stays there until it is " <>
            "deleted by hand."
        )
    end
  end

  defp remove(key, :public, item), do: Storage.delete(key, item)
  defp remove(key, :private, item), do: Storage.delete_private(key, item)

  @doc """
  The keys of the files a `variants` map names. Tolerant of a malformed or
  absent map, as `delete_unlisted/3` is.
  """
  @spec keys(term()) :: [String.t()]
  def keys(variants) when is_map(variants) do
    for {_label, %{"key" => key}} <- variants, is_binary(key), do: key
  end

  def keys(_variants), do: []
end
