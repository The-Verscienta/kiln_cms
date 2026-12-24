defmodule KilnCMS.Media.Bulk do
  @moduledoc """
  Batched bulk operations for the media library (#1316).

  ## Tagging

  Bulk tagging through `MediaItem.:update`'s merge verbs runs a full changeset
  pipeline per item — a policy pass, a `manage_relationship` load of the
  item's current tags, a tag lookup, and the join write, serially inside one
  LiveView event. A 60-item selection lands in the hundreds-of-queries range
  while the socket blocks.

  `add_tag/3` and `remove_tag/3` write the shared polymorphic `Tagging` join
  directly instead: resolve the tag once, read which items are still in the
  library and what's already linked, then one bulk insert (or one bulk
  destroy). Four guards keep the shortcut equivalent to the per-item path:

    * **The tag is resolved under the tenant first.** `manage_relationship`'s
      tenant-scoped lookup is the documented cross-org guard (see
      `Tagging`'s multitenancy comment) — without it, a foreign org's
      `tag_id` would insert straight through the join's plain FK. A tag that
      doesn't resolve (other org's, deleted, nonexistent) fails every item
      up front.
    * **The caller's write access is checked up front** (`Ash.can?` against
      `Tagging`'s create/destroy — actor-only policies, so the empty-changeset
      check is accurate). Without this, the all-already-tagged short-circuit
      would report success to a caller the policies would refuse.
    * **Only items still in the library are written (#3900).** `items` was
      loaded a while ago, and `MediaItem.:update` refuses a row trashed since
      (#2891, ADR 0052), so the ids are read again first. The rows stay locked
      until the join write commits: nobody can trash one in between. An item
      that is trashed or purged counts as failed.
    * **A failed batch counts every item as failed.** The read and the write
      are one transaction, so a failure leaves nothing written. The errors
      are logged rather than discarded.

  One difference remains: the per-item path stamps the item's `updated_at`, and
  this doesn't write the item at all.

  `items` must be records the actor's own tenant-scoped read returned (the media
  library passes its loaded grid).

  ## Deleting

  `delete/2` owns the skip-and-compensate cache contract for bulk deletes:
  each destroy suppresses `BustMediaCache`'s full published-cache clear
  (`skip_media_cache_bust`), and ONE clear runs after the loop — including
  when a destroy raises mid-loop, since an unknown number of earlier
  destroys have already committed. Keeping loop, flag, and compensating bust
  in one function body is what makes the contract enforceable rather than a
  comment two files apart.
  """

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.BustMediaCache
  alias KilnCMS.CMS.MediaItem
  alias KilnCMS.CMS.Tagging
  alias KilnCMS.Repo

  require Ash.Query
  require Logger

  @doc """
  Tag every item in `items` with `tag_id`.

  Returns `{ok_count, failed_count}` over the ITEMS (already-tagged items
  count as ok and trashed ones as failed; a tag that doesn't resolve under the
  tenant, or a caller `Tagging`'s policies refuse, fails all of them). `opts`
  must carry `:actor` and `:tenant`.
  """
  @spec add_tag([struct()], Ash.UUID.t(), keyword()) ::
          {non_neg_integer(), non_neg_integer()}
  def add_tag(items, tag_id, opts) do
    with :ok <- check_tag_in_tenant(tag_id, opts),
         :ok <- check_allowed(:create, opts) do
      write_live(items, opts, "bulk tag", &link_missing(&1, tag_id, opts))
    else
      :refused -> {0, length(items)}
    end
  end

  @doc """
  Remove `tag_id` from every item in `items`.

  Returns `{ok_count, failed_count}` over the ITEMS (items not carrying the
  tag count as ok — removing an absent link is idempotent, and a tag id that
  resolves to nothing under the tenant simply matches no rows; trashed items
  count as failed and keep their tags). `opts` must carry `:actor` and
  `:tenant`.
  """
  @spec remove_tag([struct()], Ash.UUID.t(), keyword()) ::
          {non_neg_integer(), non_neg_integer()}
  def remove_tag(items, tag_id, opts) do
    case check_allowed(:destroy, opts) do
      :refused ->
        {0, length(items)}

      :ok ->
        write_live(items, opts, "bulk untag", fn live_ids ->
          Tagging
          |> Ash.Query.filter(tag_id == ^tag_id and subject_id in ^live_ids)
          |> Ash.bulk_destroy(:destroy, %{}, bulk_opts(opts))
        end)
    end
  end

  @doc """
  Soft-delete every item in `items` (the library's bulk delete).

  Each destroy suppresses the per-record full published-cache clear; one
  clear runs after the loop whenever anything was destroyed — even when a
  destroy raises mid-loop, because earlier destroys have already committed.
  Per-item results, not all-or-nothing: an item another admin already
  trashed must not sink the rest. Returns `{ok_count, failed_count}`;
  `opts` must carry `:actor` and `:tenant`.
  """
  @spec delete([struct()], keyword()) :: {non_neg_integer(), non_neg_integer()}
  def delete(items, opts) do
    destroy_opts = scope(opts) ++ [context: %{skip_media_cache_bust: true}]

    {ok, failed} =
      try do
        Enum.split_with(items, &(CMS.destroy_media_item(&1, destroy_opts) == :ok))
      rescue
        # Expected failures come back as error tuples; a raise (DB disconnect,
        # ownership timeout) means an unknown number of destroys already
        # committed — bust before re-raising so none serves stale from cache.
        error ->
          BustMediaCache.bust()
          reraise error, __STACKTRACE__
      end

    if ok != [], do: BustMediaCache.bust()
    {length(ok), length(failed)}
  end

  # The tenant-scoped resolution `manage_relationship` performed — THE
  # cross-org guard (a foreign tag simply won't resolve under the tenant).
  defp check_tag_in_tenant(tag_id, opts) do
    case CMS.get_tag(tag_id, scope(opts)) do
      {:ok, _tag} -> :ok
      _not_found -> :refused
    end
  end

  # Tagging's write policies are actor-only SimpleChecks, so the
  # empty-changeset `Ash.can?` is an accurate gate — see the moduledoc.
  defp check_allowed(action, opts) do
    if Ash.can?({Tagging, action}, opts[:actor], tenant: opts[:tenant]),
      do: :ok,
      else: :refused
  end

  # Runs `write` on the ids of the `items` still in the library, their rows
  # locked until it commits, and counts the others as failed. All or nothing:
  # a write that fails rolls back, and then every item failed.
  defp write_live(items, opts, label, write) do
    fn ->
      with {:ok, live_ids} <- lock_live_ids(items, opts),
           %Ash.BulkResult{status: :success} <- write.(live_ids) do
        length(live_ids)
      else
        %Ash.BulkResult{errors: errors} -> Repo.rollback(errors)
        {:error, error} -> Repo.rollback(error)
      end
    end
    |> Repo.transaction()
    |> case do
      {:ok, ok} ->
        {ok, length(items) - ok}

      {:error, errors} ->
        Logger.warning("#{label} failed for #{length(items)} item(s): #{inspect(errors)}")
        {0, length(items)}
    end
  end

  defp link_missing(live_ids, tag_id, opts) do
    linked = Ash.Query.filter(Tagging, tag_id == ^tag_id and subject_id in ^live_ids)

    with {:ok, taggings} <- Ash.read(linked, scope(opts)) do
      already_tagged = MapSet.new(taggings, & &1.subject_id)

      live_ids
      |> Enum.reject(&MapSet.member?(already_tagged, &1))
      |> Enum.map(&%{subject_id: &1, tag_id: tag_id})
      |> Ash.bulk_create(Tagging, :create, bulk_opts(opts))
    end
  end

  # The ordinary read, so a trashed item isn't there, with the lock an
  # `UPDATE` takes: a trash in flight is waited for and then seen. In id order,
  # so two overlapping selections can't deadlock.
  defp lock_live_ids(items, opts) do
    ids = Enum.map(items, & &1.id)

    query =
      MediaItem
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select([:id])
      |> Ash.Query.sort(:id)
      |> Ash.Query.lock("FOR NO KEY UPDATE")

    with {:ok, live} <- CMS.list_media_items([query: query] ++ scope(opts)),
         do: {:ok, Enum.map(live, & &1.id)}
  end

  defp scope(opts), do: Keyword.take(opts, [:actor, :tenant])

  defp bulk_opts(opts) do
    scope(opts) ++
      [authorize?: true, return_errors?: true, stop_on_error?: false, return_records?: false]
  end
end
