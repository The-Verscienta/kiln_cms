defmodule KilnCMS.CMS.Changes.RecordBlockEvents do
  @moduledoc """
  Records what a write did to a document's live `blocks` column in the block
  event log (decision D14), so that `KilnCMS.History.replay/3` reproduces the
  column after every write. Every content tier: pages, posts, each generated
  type, and the entries of the admin-defined ones.

  Registered once, `on: [:create, :update]`, in the content resources'
  `changes` block rather than on the actions that accept `blocks`: the column
  is also written from `before_action` hooks (`RestoreVersion`,
  `CheckpointCollabRoom`, `FoldWorkingCopy`) and by actions that take no
  content input, so "is `blocks` changing?" asked when the changeset is built
  misses those. It is asked in the hooks instead.

  Only the live column. A working copy (`working_blocks`) is recorded when it
  is published or folded, as the change to `blocks` that makes.

  ## The document type

  `document_type/1` names the log a resource's rows are recorded under, as
  `KilnCMS.Firing` names its artifacts: a compiled type under its own atom,
  and every entry under `:entry`, whichever admin-defined type it belongs to
  (an entry's id is unique across them). A compiled type whose domain is not
  in `:content_domains` is in no registry `KilnCMS.History.DocumentEvent`
  could check its name against, so it gets no hook at all and its saves
  record nothing.

  ## The pre-image

  The "before" side is the stored row, never `changeset.data`: `:publish`
  carries no optimistic lock and `:set_oembed_metadata` bumps no
  `lock_version`, so the struct a write is built from may predate another
  write. A `before_action` hook reads the row's `blocks` under
  `FOR NO KEY UPDATE`, which also holds off another writer until this one
  commits. `FoldWorkingCopy` takes the same lock on the same row earlier in
  the transaction on the retiring transitions; a transaction re-locking a row
  it already holds waits for nobody.

  The hook is added by a global change, so it runs after the action's own
  hooks, which only edit the changeset: what it reads is what is stored, and
  the lock is taken as close to the `UPDATE` as a hook can be. It reads only
  when the changeset is changing `blocks` by then. Ash returns the caller's
  struct for a column the `UPDATE` did not write, so a `blocks` that is not in
  the changeset is unchanged in the row, whatever the returned record says,
  and that write records nothing and takes no lock.

  A row the read cannot see (trashed: the archival filter hides it) or a
  `blocks` forced in by a hook that ran after this one leaves no pre-image.
  The write then records a snapshot of what it stored, unless the log's head
  already says exactly that.

  ## What is written

  In `after_action`, inside the write's transaction and ahead of the action's
  other `after_action` hooks: a failed append fails the save, because a log
  that silently disagrees with the column is worse than no log.

  Nothing when the canonical block list did not change. Otherwise the events
  of `KilnCMS.History.Diff`, or a single `:snapshot` of the new list when

    * the document is created with blocks;
    * the diff cannot be told by block id (`KilnCMS.History.Diff.events/2`);
    * one of the events would take a sequence number that is a multiple of
      `snapshot_every/0`, which bounds how many events a replay folds.

  A `:snapshot` of the pre-image goes first when the log is not at it: the
  document has no events yet (it predates the log), or the newest event's
  `"head"` digest is not the pre-image's, which is what a column rewritten
  around the log looks like (`KilnCMS.CMS.BlockBackfill`). When that pre-image
  is empty the new list's snapshot says the same in one event.

  The last event of a batch carries the `"head"` digest of the new list.

  Sequence numbers come from one read of the newest event. By then this
  transaction holds the row lock its own `UPDATE` took, so no other writer of
  the document can be between that read and the appends.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.History

  # A batch that would cross a multiple of this is one snapshot instead.
  @snapshot_every 50

  @pre_image :kiln_blocks_pre_image

  @doc "The interval, in sequence numbers, at which a snapshot is forced."
  @spec snapshot_every() :: pos_integer()
  def snapshot_every, do: @snapshot_every

  @impl true
  def change(changeset, _opts, context) do
    case document_type(changeset.resource) do
      nil ->
        changeset

      type ->
        changeset
        |> read_pre_image()
        |> Ash.Changeset.after_action(&record(&1, &2, type, actor_id(context.actor)),
          prepend?: true
        )
    end
  end

  @doc """
  The `document_type` `resource`'s events are recorded under: `:entry` for the
  generic entry tier, a compiled content type's own atom, and `nil` for a
  resource that is neither or a compiled type no registry lists.

  The entry tier is asked for first. It exports `__kiln_dynamic_entry__/0` and
  not `__kiln_content_type__/0`, so a test for the second alone leaves every
  entry unrecorded.
  """
  @spec document_type(Ash.Resource.t()) :: atom() | nil
  def document_type(resource) do
    cond do
      function_exported?(resource, :__kiln_dynamic_entry__, 0) -> :entry
      function_exported?(resource, :__kiln_content_type__, 0) -> registered(resource)
      true -> nil
    end
  end

  # What `KilnCMS.Firing.Validations.KnownDocumentType` admits on the append,
  # asked here first: an append it refused would fail the save.
  defp registered(resource) do
    type = resource.__kiln_content_type__()
    if ContentTypes.type?(type), do: type
  end

  # Matched by module name, not `%User{}`: the struct would make every content
  # resource wait on the user resource to compile.
  defp actor_id(%{__struct__: KilnCMS.Accounts.User, id: id}), do: id
  defp actor_id(_api_key_or_system_or_nobody), do: nil

  # ── before the write ───────────────────────────────────────────────────────

  defp read_pre_image(%{action_type: :create} = changeset), do: changeset

  defp read_pre_image(changeset) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      if Ash.Changeset.changing_attribute?(changeset, :blocks),
        do: keep_pre_image(changeset),
        else: changeset
    end)
  end

  defp keep_pre_image(changeset) do
    case stored_blocks(changeset) do
      {:ok, %{blocks: blocks}} ->
        Ash.Changeset.put_context(changeset, @pre_image, TypedBlocks.canonical(blocks))

      {:ok, nil} ->
        changeset

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp stored_blocks(%{data: %{id: id, org_id: org_id}, resource: resource}) do
    # authorize?: false — the row the caller's own write was already authorized
    # to make, re-read under a lock for the one column that write replaces.
    # It goes nowhere but the event log, which only the organization's admins
    # read. The writer is often a system actor with no read grant on content
    # (the scheduler, the oEmbed worker), as in `FoldWorkingCopy`.
    resource
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:blocks])
    |> Ash.Query.lock("FOR NO KEY UPDATE")
    |> Ash.read_one(authorize?: false, tenant: org_id)
  end

  # ── after the write ────────────────────────────────────────────────────────

  defp record(%{action_type: :create}, record, type, actor_id) do
    case TypedBlocks.canonical(record.blocks) do
      [] -> {:ok, record}
      post -> append(record, type, actor_id, &created(&1, post))
    end
  end

  defp record(changeset, record, type, actor_id) do
    if Ash.Changeset.changing_attribute?(changeset, :blocks) do
      post = TypedBlocks.canonical(record.blocks)

      case changeset.context do
        %{@pre_image => ^post} -> {:ok, record}
        %{@pre_image => pre} -> append(record, type, actor_id, &changed(&1, pre, post))
        _no_pre_image -> append(record, type, actor_id, &unknown(&1, post))
      end
    else
      {:ok, record}
    end
  end

  defp append(record, type, actor_id, plan) do
    latest = History.latest(type, record.id, record.org_id)
    seq = if latest, do: latest.seq, else: 0

    case latest |> plan.() |> bound(seq) do
      [] ->
        {:ok, record}

      events ->
        opts = [after_seq: seq, org_id: record.org_id, actor_id: actor_id]

        with {:ok, _events} <- History.record_batch(type, record.id, events, opts),
             do: {:ok, record}
    end
  end

  # ── the batch ──────────────────────────────────────────────────────────────
  # Each plan answers `{baseline, events, post}`: the snapshot of the
  # pre-image the log is missing (or none), the events without a head, and the
  # list they leave the log at.

  defp created(_latest, post), do: {[], [snapshot(post)], post}

  defp changed(latest, pre, post) do
    # The log is missing the pre-image when it is not at it. An empty
    # pre-image needs no event of its own: a snapshot of the new list says the
    # same in one.
    behind? = not at_head?(latest, pre)
    baseline = if behind? and pre != [], do: [snapshot(pre)], else: []

    case History.Diff.events(pre, post) do
      :snapshot -> {baseline, [snapshot(post)], post}
      {:ok, _events} when behind? and pre == [] -> {[], [snapshot(post)], post}
      {:ok, events} -> {baseline, events, post}
    end
  end

  defp unknown(latest, post) do
    if at_head?(latest, post), do: {[], [], post}, else: {[], [snapshot(post)], post}
  end

  defp at_head?(nil, _blocks), do: false
  defp at_head?(%{head: head}, blocks), do: head == History.digest(blocks)

  defp snapshot(blocks), do: {:snapshot, %{"blocks" => blocks}}

  defp bound({_baseline, [], _post}, _seq), do: []

  # The baseline survives the bound: it is the only record of what the
  # document held before the log reached it.
  defp bound({baseline, events, post}, seq) do
    batch = baseline ++ events

    batch =
      if Enum.any?((seq + 1)..(seq + length(batch)), &(rem(&1, @snapshot_every) == 0)),
        do: baseline ++ [snapshot(post)],
        else: batch

    {last_kind, last_payload} = List.last(batch)

    List.replace_at(
      batch,
      -1,
      {last_kind, Map.put(last_payload, "head", History.digest(post))}
    )
  end
end
