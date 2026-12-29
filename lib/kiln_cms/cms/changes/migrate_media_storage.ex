defmodule KilnCMS.CMS.Changes.MigrateMediaStorage do
  @moduledoc """
  Relocates a `MediaItem`'s blob between public and private storage (#481)
  when `audience` changes to or from `:public`.

  Only runs when `audience` is actually changing — an unrelated metadata edit
  (alt text, caption) never touches storage. A transition between two
  *gated* audiences (e.g. `:member` -> `:staff`) needs no relocation at
  all — the blob is already sitting in private storage; only the `audience`
  column changes.

  Two rules enforced here, not in a separate validation, because both need
  to know the transition this change is about to perform:

    * **going public -> gated requires private storage to actually be
      configured** (`KilnCMS.Storage.private_available?/0`) — refused
      outright rather than silently leaving the blob in public storage while
      the row claims to be gated (see `KilnCMS.Storage.S3`'s moduledoc on why
      a public bucket can't fake this);
    * **an image may not be gated** — an image keeps its responsive-variant
      pipeline, which assumes public storage throughout
      (`KilnCMS.Media.VariantWorker` re-fetches originals by public key).
      Documents (#481) and A/V (#494) may both be gated; a members-only video
      is exactly as reasonable as a members-only PDF.

  ## Gating discards derived public blobs

  Video items carry one derived artifact in `variants`: a poster frame
  (`KilnCMS.Media.AVWorker`), written to **public** storage because a public
  video's poster is a plain `<img src>`. A still from a members-only video is
  not something that should stay world-readable once the video isn't, so
  gating deletes those blobs and clears the map rather than relocating them —
  a poster has no reader that could fetch it privately (`<img>` sends no
  Range, needs no counter, and would need a whole second gated route to serve
  from). Un-gating re-derives it (#821) — see `requeue_poster_if_ungated/2`
  below. An editor can still pick a poster by hand on the `video` block, and
  that choice always wins: it lives on the block, not on this row.

  ## Copy-then-delete, not move

  The blob is copied to its new location and `storage_key`/`url` updated on
  the changeset **before** the database commits (`before_action`); the old
  blob is only deleted **after the transaction actually commits**
  (`after_transaction`, not `after_action` — `after_action` still runs
  *inside* the transaction, before commit, so deleting there could drop the
  old blob and then have the surrounding write roll back for an unrelated
  reason, orphaning the row on a since-deleted key).

  A change that fails after the copy, for whatever reason, deletes the copy
  (`discard_copy/2`): an un-gate's is the original, in public storage. That is
  why the copy's key is chosen up front, in `change/3`, and kept in the
  changeset's context: an `after_transaction` hook of a failed action is given
  the changeset as it was before its `before_action` hooks ran. A retry of the
  same changeset copies to the same key, so there is one to delete. What this
  cannot cover is the process ending between the copy and the commit, because
  its node is killed or because it runs in a job stopped by its timeout: that
  leaves a file under a random key that no row names.

  ## The public files of a newly restricted item

  Until they are deleted, the original and the poster of an item that was just
  restricted can be fetched by anyone who has their old addresses. So their
  delete is not left to this process alone: the job that does it
  (`KilnCMS.Media.PublicCopyRemoval`) is inserted in the action's transaction
  (`after_action`), which makes it exist exactly when the write committed. It
  retries a store that refuses, and says so on the item when it can't. The
  delete after the commit is still tried here first, so the files normally go
  at once. The private copy an un-gate leaves behind is nobody's to fetch, and
  is deleted here only.

  Which file to copy, which files to delete and whether the item is moving at
  all are read from the row inside the action, never from the caller's record
  (see `migrate/1`). A poster recorded by a job that finishes after the gate is
  refused by the job's own write (`KilnCMS.CMS.Changes.AddGeneratedPoster`).

  ## Not inside a caller's transaction

  Both cleanups take the end of this action's transaction for the end of the
  matter, which it is only when the action opened it. Inside a caller's
  transaction, a `Repo.rollback/1` thrown through the action skips the hooks,
  so the copy stays; and an outer rollback after the action has succeeded puts
  back a row whose old file is already deleted. No caller changes an audience
  inside a transaction of its own, and a new one must not.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.Changes.LockMediaRow
  alias KilnCMS.Media.{PublicCopyRemoval, StoreProbe, VariantFiles}
  alias KilnCMS.Storage

  require Logger

  # What says where the item's file is.
  @moved_by [:audience, :storage_key, :quarantined]

  # Where in the changeset's context the copy's key is.
  @copy_key :media_copy_key

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :audience) do
      changeset
      |> Ash.Changeset.put_context(@copy_key, copy_key(changeset.data))
      |> Ash.Changeset.before_action(&migrate/1)
      |> Ash.Changeset.after_action(&queue_public_copy_removal/2)
      |> Ash.Changeset.after_transaction(&cleanup_old_blob/2)
      |> Ash.Changeset.after_transaction(&discard_copy/2)
      |> Ash.Changeset.after_transaction(&requeue_poster_if_ungated/2)
      |> Ash.Changeset.after_transaction(&mark_volume/2)
    else
      changeset
    end
  end

  # The checks inside the transaction mark nothing (`Storage.LocalVolume`), and
  # an installation may restrict files without ever holding an upload.
  defp mark_volume(_changeset, result) do
    if match?({:ok, _record}, result), do: Storage.LocalVolume.establish_all()
    result
  end

  # In the transaction, so the job is there if and only if the item was
  # restricted (see the moduledoc). `changeset.data` is the row as `settle/2`
  # locked it.
  defp queue_public_copy_removal(changeset, record) do
    case earlier_public_keys(changeset.data, record) do
      [] -> :ok
      keys -> changeset.data |> PublicCopyRemoval.job(keys) |> Oban.insert!()
    end

    {:ok, record}
  end

  # The public files `before` named that `record`, restricted by this write,
  # no longer does: its original, and what its `variants` listed (a video's
  # poster, cleared on the way in). `[]` for a write that did not move the
  # original out of public storage.
  defp earlier_public_keys(before, record) do
    if record.audience != :public and is_binary(before.storage_key) and
         before.storage_key != record.storage_key do
      [
        before.storage_key
        | VariantFiles.keys(before.variants) -- VariantFiles.keys(record.variants)
      ]
    else
      []
    end
  end

  defp copy_key(item), do: Storage.generate_key(item.filename || item.storage_key || "")

  # Gating a video deletes its poster — row and blob — because a poster renders
  # as a plain `<img>` from PUBLIC storage, and a still of a members-only video
  # must not stay world-readable.
  #
  # Nothing brought it back on the way out, so a video that was gated and then
  # made public again had no poster for the rest of its life and opened on a
  # black frame (#821). Re-derive it.
  #
  # `after_transaction`, like the blob cleanup above: enqueuing from
  # `after_action` would put a job on the queue that a rolled-back transaction
  # never justified, and the worker would then find the item still gated.
  defp requeue_poster_if_ungated(_changeset, {:ok, record}) do
    if ungated_playable?(record) and not generated_poster?(record) do
      KilnCMS.Media.Ingest.enqueue_processing(record)
    end

    {:ok, record}
  end

  defp requeue_poster_if_ungated(_changeset, other), do: other

  # Video, not `playable?/1`. Audio is playable but `AVWorker.put_poster/4`
  # only writes a poster for video, so an audio item can never satisfy the
  # skip below — every un-gate would stream the whole blob out of storage to
  # re-probe a duration it already has and write nothing. A job that cannot
  # produce the thing it is enqueued to produce should not be enqueued.
  #
  # Deliberately NOT also gated on `AVProcessor.available?()`. That asks
  # whether ffmpeg is on *this* node, and this runs in the web process while
  # the job runs wherever the `:media` queue lives — a deployment that keeps
  # ffmpeg on the worker image and off the web image (a normal split, since it
  # is an optional dependency) would silently never re-derive, with no log
  # line, because the guard's whole job is to enqueue nothing. The worker
  # already tolerates a missing binary; that is where the question belongs.
  defp ungated_playable?(%{audience: :public, content_type: type}),
    do: KilnCMS.MediaKind.of(type) == :video

  defp ungated_playable?(_record), do: false

  # Only skips work already done. This deliberately does NOT try to detect a
  # hand-picked poster, because it cannot and does not need to: a poster an
  # editor chose lives on the BLOCK (`poster_media_id`), `Blocks.Video`'s
  # `poster_src/1` prefers it over anything else, and it never reads the
  # library item's `variants` at all. So re-deriving here cannot replace an
  # editor's choice — the two are different fields and the block's wins.
  defp generated_poster?(%{variants: variants}) when is_map(variants),
    do: Map.has_key?(variants, KilnCMS.AVProcessor.poster_label())

  defp generated_poster?(_record), do: false

  # Decided from the row, not from the caller's copy of it, which may be older
  # than the file's last move or the poster's write. The row is read twice:
  #
  #   1. without a lock, for the copy. That can be a 500 MB video, and holding
  #      the row for it would hold up every other write of the item;
  #   2. locked (`Changes.LockMediaRow`) once the copy is there. If the file
  #      moved or the item was trashed in between, the change is refused, and
  #      `discard_copy/2` drops the copy. If not, nothing can move it, or
  #      record a new poster, before this commits.
  #
  # `variants` is cleared after step 2, so it is compared with, and the files
  # deleted afterwards are named by, the locked row.
  defp migrate(changeset) do
    with {:ok, changeset} <- LockMediaRow.reload(changeset),
         %{data: %{archived_at: nil, audience: from}} <- changeset,
         to = Ash.Changeset.get_attribute(changeset, :audience),
         :ok <- gate_check(changeset, from, to),
         {:ok, copy} <- relocate_for_transition(changeset, from, to) do
      settle(changeset, copy)
    else
      {:error, message} -> gate_error(changeset, message)
      # Gone, or in the trash: what the action's own filter answers, before
      # any file is copied.
      _gone -> stale(changeset)
    end
  end

  defp settle(%{data: before} = changeset, copy) do
    case LockMediaRow.lock(changeset) do
      {:ok, %{data: %{archived_at: nil} = data} = locked} ->
        if Map.take(data, @moved_by) == Map.take(before, @moved_by) do
          put_copy(locked, copy)
        else
          gate_error(changeset, "the item's file was moved meanwhile; try again")
        end

      # Purged, or in the trash by now.
      _gone ->
        stale(changeset)
    end
  end

  defp put_copy(changeset, nil), do: changeset

  defp put_copy(changeset, copy) do
    changeset
    |> Ash.Changeset.force_change_attribute(:storage_key, copy.key)
    |> Ash.Changeset.force_change_attribute(:url, copy.url)
    |> clear_variants(copy)
  end

  # public -> gated: no public poster frame either (see the moduledoc).
  defp clear_variants(changeset, %{private?: true}),
    do: Ash.Changeset.force_change_attribute(changeset, :variants, %{})

  defp clear_variants(changeset, _copy), do: changeset

  defp stale(changeset) do
    Ash.Changeset.add_error(
      changeset,
      Ash.Error.Changes.StaleRecord.exception(
        resource: changeset.resource,
        filter: changeset.filter
      )
    )
  end

  # A quarantined upload (#1122) is in private storage under a key the strip
  # is about to publish, whatever its audience says: neither direction can be
  # carried out until it is released.
  defp gate_check(%{data: %{quarantined: true}}, from, to) when from != to,
    do: {:error, "the upload is still being processed; try again once it is ready"}

  # Un-gating (-> :public) is always allowed — only the *gating* direction
  # needs to prove it's safe.
  defp gate_check(_changeset, _from, :public), do: :ok

  defp gate_check(changeset, from, _to) do
    cond do
      not gateable?(changeset.data.content_type) ->
        {:error, "an image may not be gated to a non-public audience"}

      from == :public and not Storage.private_available?(changeset.data) ->
        {:error,
         "gating requires private storage to be configured — see KilnCMS.Storage.S3's " <>
           "moduledoc for the :private_bucket setting"}

      true ->
        :ok
    end
  end

  # `{:ok, copy}`, or `{:ok, nil}` when the file stays where it is.
  defp relocate_for_transition(changeset, from, to) do
    cond do
      from == to ->
        {:ok, nil}

      from == :public ->
        # public -> gated: no public URL to hand out once it's gated.
        relocate(changeset, false, &Storage.store_private/3, nil)

      to == :public ->
        # gated -> public: restore the ordinary public URL.
        relocate(changeset, true, &Storage.store/3, &Storage.url/2)

      true ->
        # gated -> a different gated audience: already in private storage.
        {:ok, nil}
    end
  end

  defp gate_error(changeset, message),
    do: Ash.Changeset.add_error(changeset, field: :audience, message: message)

  # Images keep the public responsive-variant pipeline (VariantWorker
  # re-fetches originals from public storage) — gating is document-only.
  defp gateable?(content_type), do: is_binary(content_type) and not image?(content_type)
  defp image?(content_type), do: String.starts_with?(content_type, "image/")

  # `old_key`/generated temp path are server-built, never user input — the
  # traversal warning is a false positive (same reasoning as ImageProcessor's
  # temp-file writes).
  # sobelow_skip ["Traversal.FileModule"]
  defp relocate(%{data: item} = changeset, private_source?, store, url_fn) do
    new_key = Map.fetch!(changeset.context, @copy_key)
    old_key = item.storage_key
    tmp = Path.join(System.tmp_dir!(), "#{Ecto.UUID.generate()}-media-migrate")

    try do
      # `copy_to_file/3` rather than a `fetch` + `File.write`: since #494 a
      # media item can be a 500 MB video, and gating one is an ordinary editor
      # action on the request path — reading the blob whole would put that
      # much on the LiveView process's heap.
      #
      # Both ends are the item's own store (#1559): moving between its public
      # and private buckets never moves it to another site's or the operator's.
      with {:ok, site} <- Storage.locate(item),
           :ok <- target_ready(item, private_source?),
           :ok <- Storage.copy_to_file(old_key, tmp, private?: private_source?, at: site),
           :ok <- copying(new_key, if(private_source?, do: :public, else: :private)),
           {:ok, ^new_key} <- store.(new_key, tmp, site),
           :ok <- confirm_copy(item, new_key, tmp, private_source?) do
        {:ok,
         %{key: new_key, url: url_fn && url_fn.(new_key, site), private?: not private_source?}}
      else
        {:error, reason} when is_binary(reason) ->
          {:error, "couldn't relocate storage: #{reason}"}

        {:error, reason} ->
          {:error, "couldn't relocate storage: #{inspect(Storage.strip_error(reason))}"}
      end
    after
      File.rm(tmp)
    end
  end

  # The original is deleted after the move, so a move is refused while the
  # directory it goes to looks like an unmounted volume's (#4020, #4024).
  defp target_ready(item, true = _to_public) do
    with {:error, :public_volume_away} <- StoreProbe.public_dir_ready(item) do
      {:error,
       "the public media directory doesn't hold the files other media items have there, as " <>
         "when its volume isn't mounted"}
    end
  end

  defp target_ready(item, _to_private) do
    with {:error, :private_volume_away} <- StoreProbe.private_dir_ready(item) do
      {:error, "the private media directory isn't the volume Kiln keeps restricted files in"}
    end
  end

  # And the original goes only once its copy reads back whole.
  # sobelow_skip ["Traversal.FileModule"]
  defp confirm_copy(item, key, tmp, to_public?) do
    copy = if to_public?, do: :public, else: :private

    with {:ok, %{size: size}} <- File.stat(tmp),
         {:error, reason} <- StoreProbe.confirm_copy(item, key, size, copy) do
      # The log only: a store's answer can name its credentials' account.
      Logger.error(
        "Media #{item.id}: its new copy in #{Storage.describe(item, copy)} could not be " <>
          "read back, so its audience was not changed: #{inspect(Storage.strip_error(reason))}"
      )

      {:error, "its #{copy} copy could not be read back"}
    end
  end

  # Notes that the store is about to be given a copy under `key`, from when on
  # there may be one, whatever the store answers. In the process, which runs
  # the whole action, because an `after_transaction` hook of a failed action
  # sees nothing its `before_action` hooks put on the changeset. The key is this
  # changeset's own, so no other change reads the note; `discard_copy/2` takes
  # it away, and a retry of the changeset makes a new one.
  defp copying(key, visibility) do
    Process.put({__MODULE__, key}, visibility)
    :ok
  end

  # `after_transaction`, not `after_action` — this delete is irreversible
  # external state, and must only happen once the DB write it depends on has
  # actually committed (see the moduledoc). A failed/rolled-back result
  # passes straight through, to `discard_copy/2`.
  #
  # `changeset.data` is the row as `settle/2` locked it, so what is deleted is
  # what the row named when this write replaced it.
  defp cleanup_old_blob(changeset, {:ok, record} = result) do
    old_key = changeset.data.storage_key

    # Guard on the KEY actually having changed, not just `audience` — a
    # gated-to-differently-gated transition changes `audience` but never
    # relocates the blob, so `old_key == record.storage_key` there, and
    # "cleaning up" would delete the still-live blob out from under the row.
    if old_key != record.storage_key do
      # The blob's OLD location is public exactly when its NEW audience is
      # gated (it came FROM public); otherwise it came from private storage.
      if record.audience == :public do
        VariantFiles.delete(old_key, :private, changeset.data)
      else
        # The original, and the files the row's `variants` named until they
        # were cleared on the way in (#494). The first try only: the job
        # queued with the write deletes whatever is left.
        PublicCopyRemoval.attempt_now(
          changeset.data,
          earlier_public_keys(changeset.data, record)
        )
      end
    end

    result
  end

  defp cleanup_old_blob(_changeset, result), do: result

  # The action failed: the copy goes, unless the row names it after all. A
  # connection lost at the commit reports an error for a write that landed, and
  # then it is the file the write replaced that has to go. `changeset.data` is
  # the caller's record here, which may be older than the row, so that is a best
  # effort: a file it does not name is not known to anybody.
  #
  # A change refused before its copy was begun (forbidden, invalid, an image)
  # left no note of one (`copying/2`), and asks nothing of the row or the store.
  defp discard_copy(changeset, result) do
    key = Map.fetch!(changeset.context, @copy_key)
    visibility = Process.delete({__MODULE__, key})

    if visibility && match?({:error, _error}, result),
      do: discard_unnamed(changeset, key, visibility)

    result
  end

  defp discard_unnamed(%{data: item} = changeset, key, visibility) do
    case LockMediaRow.current(item) do
      {:ok, %{storage_key: ^key} = row} ->
        cleanup_old_blob(changeset, {:ok, row})

      {:ok, _row} ->
        VariantFiles.delete(key, visibility, item)

      {:error, reason} ->
        Logger.warning(
          "Media #{item.id}: changing its audience failed, and whether its row names the " <>
            "copy #{key} in #{Storage.describe(item, visibility)} could not be checked " <>
            "(#{Exception.message(reason)}). If it does not, delete that copy by hand."
        )
    end
  end
end
