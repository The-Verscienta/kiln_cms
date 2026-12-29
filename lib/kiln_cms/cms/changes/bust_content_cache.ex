defmodule KilnCMS.CMS.Changes.BustContentCache do
  @moduledoc """
  Invalidates the published-content cache (`KilnCMS.Cache`) after any write that
  could change what the public delivery layer serves.

  Attached globally to content create/update/destroy actions, it only busts when
  published content is involved — the record is published *after* the change
  (publish, edit-while-published) or was published *before* it (unpublish,
  archive, soft-delete). Draft-only writes (e.g. autosave) are skipped, so heavy
  editing doesn't churn the cache.

  Invalidation is **per record**, not a full clear: only the affected
  `{type, slug}` keys are dropped (`Cache.bust_everywhere/3`). A slug edit
  busts both the old and new slug so neither the stale nor the renamed entry
  lingers.

  ## On every node

  The busts go through `KilnCMS.Cache.ClusterBust`, not just this node's
  cache. With a node-local bust, an unpublish, a trash, an expiry, or an
  audience change on a live page reached only the node that took the write,
  and every other node went on serving the old anonymous HTML until the
  hour's TTL, including a page just made member-only. A re-fire wave busts
  locally on purpose (`KilnCMS.Cache.bust/3` says why), unless a withdrawal
  started it (`KilnCMS.Firing.RefireWorker`, "Which nodes drop the page");
  this write is one record, so it costs one message per slug plus one for the
  listings.

  ## After the commit

  It used to run in `after_action`, inside the write's transaction, so a
  reader between the bust and the COMMIT missed the cache, read the pre-write
  row and re-cached it for a full TTL — the race `BustFeedSettings` documents.
  Now it runs in `after_transaction`, through `KilnCMS.AfterCommit.run/1`:
  after this write's own commit, or, for a write inside a release go-live,
  after the whole release commits. That window used to be as long as the
  go-live.
  """
  use Ash.Resource.Change

  alias KilnCMS.Cache

  # The working copy's own writes (docs/working-copy.md) touch only the working
  # columns, which no delivery read serves — so a save to a live document
  # leaves its cached page alone (#1815). Publishing the copy goes through
  # `:publish_changes`, which busts like any live edit.
  @working_copy_actions [:save_working_copy, :discard_changes]

  # Only ever run from inside a publish or an unpublish (`RecordPublishedVersion`,
  # `ClearPublishedVersion`), whose own bust drops the same keys after it
  # commits. Busting here too would be redundant, and early: the pointer write
  # runs inside the enclosing action's transaction (or the release's), so its
  # `after_transaction` hook would fire before that commits.
  @pointer_actions [:set_published_version_id]

  @impl true
  def change(%{action: %{name: name}} = changeset, _opts, _context)
      when name in @working_copy_actions or name in @pointer_actions,
      do: changeset

  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, record} = result ->
        if published_involved?(changeset, record), do: bust_after_commit(changeset, record)
        result

      _changeset, result ->
        result
    end)
  end

  defp bust_after_commit(changeset, record),
    do: KilnCMS.AfterCommit.run(fn -> bust(changeset, record) end)

  # Drop the keys for this record's slug(s). `changeset.data` carries the
  # pre-change slug, `record` the post-change one — busting both covers a slug
  # rename (and collapses to one key when unchanged).
  defp bust(changeset, record) do
    type = cache_type(changeset.resource, record)
    # The record's own tenant (epic #336) — cache keys are per-org, so a bust
    # only drops this site's entries.
    org_id = record.org_id

    [changeset.data, record]
    |> Enum.map(&Map.get(&1, :slug))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.each(&Cache.bust_everywhere(org_id, type, &1))

    # A publish/unpublish changes the set of public URLs, so the cached sitemap,
    # llms.txt and feeds (all keyed separately from per-record entries) must be
    # dropped too, in one message. A feed is the one of these a human
    # subscribes to, so a stale one is a missed notification rather than a slow
    # crawl.
    #
    # The record's own locale rides along (#720): a French publish has to drop
    # `/fr/feed.xml` as well as the default-locale ones. `locale` is a plain
    # attribute already on the struct, so this costs no read — which is exactly
    # why it does not fall under the "cannot load relationships in an
    # after_action" rule that keeps the taxonomy segments out. Both sides of
    # the write, as with the slug: a document leaves the feeds of the language
    # it was live in.
    [changeset.data, record]
    |> Enum.map(&Map.get(&1, :locale))
    |> Enum.uniq()
    |> Enum.each(&Cache.bust_listings_everywhere(org_id, type, &1))
  end

  # The cache key's type segment. Compiled types use their type atom; entries
  # (the generic dynamic tier) are cached under their dynamic type's name, so
  # one dynamic type's invalidation can't touch another's keys.
  defp cache_type(resource, record) do
    if function_exported?(resource, :__kiln_dynamic_entry__, 0) do
      # authorize?: false — a system read after the write committed: no
      # actor, and `tenant: record.org_id`
      # because `TypeDefinition` is org-scoped — a tenant-less read errors under
      # strict tenancy and the entry's cache would then be busted under the
      # wrong key (#1309).
      case KilnCMS.CMS.get_type_definition(record.type_definition_id,
             authorize?: false,
             tenant: record.org_id
           ) do
        {:ok, definition} -> definition.name
        # Archived/gone definition: bust under a namespaced fallback key.
        _ -> "entry"
      end
    else
      to_string(resource.__kiln_content_type__())
    end
  end

  defp published_involved?(changeset, record) do
    state(record) == :published or state(changeset.data) == :published
  end

  defp state(%{state: state}), do: state
  defp state(_), do: nil
end
