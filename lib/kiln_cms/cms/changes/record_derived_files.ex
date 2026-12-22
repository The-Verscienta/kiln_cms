defmodule KilnCMS.CMS.Changes.RecordDerivedFiles do
  @moduledoc """
  Keeps a media item's derived files (`variants`: an image's renditions, a
  video's poster frame) and the files in public storage in step, for the media
  pipeline's `:record_processing` write.

    * **Only a public item lists derived files.** They live in public storage,
      so an item gated by the time a job writes back gets everything else the
      job measured and no `variants`. The row is locked first
      (`Changes.LockMediaRow`), so a gate either committed before and is seen
      here, or waits for this write and then clears what it recorded
      (`Changes.MigrateMediaStorage`).
    * **A file the row stops listing is deleted**, once the write has
      committed. The files are the ones the locked row named, not the ones the
      job read when it started: nothing else in the system can find a file no
      row names.

  The workers record new files through `:record_poster` and
  `:complete_derivation`, whose conditions are part of the `UPDATE`
  (`Changes.AddGeneratedPoster`, `Changes.SameDerivationRequest`). What this
  does for them is take the files off an item that is gated by the time the A/V
  worker writes its measurements.

  The files a job stored and this write did not record are the job's to delete.
  It can tell from the returned item
  (`KilnCMS.Media.VariantFiles.delete_unlisted/3`).
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.Changes.LockMediaRow
  alias KilnCMS.Media.VariantFiles

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.before_action(&settle/1)
    |> Ash.Changeset.after_transaction(&delete_replaced/2)
  end

  defp settle(changeset) do
    case LockMediaRow.lock(changeset) do
      {:ok, %{data: %{audience: :public}} = locked} ->
        locked

      {:ok, locked} ->
        locked
        |> Ash.Changeset.force_change_attribute(:variants, %{})
        |> Ash.Changeset.force_change_attribute(:variant_failures, %{})

      :gone ->
        changeset
    end
  end

  # `changeset.data` is the locked row here: the update hands on the changeset
  # its `before_action` hooks returned.
  defp delete_replaced(changeset, {:ok, item} = result) do
    VariantFiles.delete_unlisted(changeset.data.variants, item.variants, item)
    result
  end

  defp delete_replaced(_changeset, result), do: result
end
