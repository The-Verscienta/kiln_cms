defmodule KilnCMS.CMS.Preparations.PageReadableLinks do
  @moduledoc """
  Pages a read of `KilnCMS.CMS.ContentLink` over the links its reader may see,
  not over every link the filter matches.

  Below editor a link is readable only when both of its ends are
  (`KilnCMS.CMS.Checks.LinkEndsReadable`), and that check is a runtime one: the
  rows are fetched, then the unreadable ones are dropped. A `limit`, an
  `offset` or a page is applied in the fetch, before the drop, so the page a
  reader got depended on rows they may not see. A link from a draft that
  matched the filter and sorted first emptied a page of one, moved a readable
  link to the next offset and set `has_more`; with a filter on `label`,
  `metadata`, `source_id` or `target_id` that told a key below editor, through
  MCP's `read_content_links`, what a link to or from an unpublished record
  holds and which record it is.

  So for such a reader a read that is limited, offset or paged first finds the
  readable links its page is made of, and keeps only those. The limit, the
  offset, the cursor and `has_more` then count readable links only.

  ## How the page is found

  The links the read's filter matches are walked in the read's own order,
  200 at a time, from where the page starts: after (or before) its cursor,
  else from the first. Each batch's ends are re-read as the reader, exactly as
  the check does, and the walk stops as soon as it holds the page: its
  `offset`, its `limit` and one more, which is what `has_more` is decided
  from. One page costs the links walked to fill it, not the site's.

  A walk is given 2000 links at most. Past that it stops and the read is
  refused with one error, whatever was walked. A default page of 25 is filled
  within it unless fewer than 26 of 2000 consecutive matching links are
  readable, and at worst a call makes ten rounds of one read of the links and
  one of their ends per content resource. A reader who is refused narrows the
  filter (`source_id` or `target_id` is how a record's links are asked for).

  The refusal is itself an answer: it says that more than 2000 links match
  from where the page starts and that nearly all of the first 2000 are not
  the reader's to see. It says nothing below that number, and never which
  links. An offset past the budget is refused the same on a site where every
  link is readable.

  A read with no limit, offset or page is left alone: every matching row
  reaches the check, and nothing is cut off before it. That is every load of
  `content_links` / `incoming_links`.

  ## Who is not walked for

  The ones the policy admits before the runtime check, read off the query as
  it is run rather than as it was prepared (a query may be built without its
  actor): an `authorize?: false` read, the `:cms_bookkeeping` system actor,
  and an editor or admin of the org.

  ## Timing

  A walk that finds no link still re-reads one (absent) end, so a filter that
  matches nothing and one that matches a single link the reader may not see
  make the same reads. A filter that matches more than a batch of such links
  takes a further round per batch.
  """
  use Ash.Resource.Preparation

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Checks.LinkEndsReadable
  alias KilnCMS.CMS.ContentLink
  alias KilnCMS.CMS.PreviewGrant

  require Ash.Query
  require Logger

  # Links read, and their ends resolved, in one round. Under the action's
  # largest page (250).
  @batch 200

  # Links one call may walk: ten rounds.
  @budget 2000

  # No record's id: the end a walk that found nothing re-reads.
  @nobody "00000000-0000-0000-0000-000000000000"

  @refusal "matches too many links to page through: narrow it, by source_id or target_id"

  @doc "The links one call may walk before it is refused."
  @spec budget() :: pos_integer()
  def budget, do: @budget

  @impl true
  def prepare(query, _opts, _context) do
    # Decided when the read runs: the API layers set the page and the filter in
    # their own order, and a query may be prepared before it is given its
    # actor. Pagination is applied after this hook.
    Ash.Query.before_action(query, fn query ->
      if cut?(query) and walked_for?(query), do: keep_readable(query), else: query
    end)
  end

  # Anything that could leave a matching row out of what the check is given.
  defp cut?(%Ash.Query{} = query) do
    query.page not in [nil, false] or not is_nil(query.limit) or query.offset not in [nil, 0]
  end

  # The read policy's own order: the flag, the system clause, the tier.
  defp walked_for?(%Ash.Query{context: context} = query) do
    private = Map.get(context, :private, %{})
    actor = Map.get(private, :actor)

    cond do
      # authorize?: false — a match on the read's own flag, not a bypass: no
      # policy drops a row of such a read, so its page is already whole.
      Map.get(private, :authorize?) == false -> false
      match?(%KilnCMS.SystemActor{subsystem: :cms_bookkeeping}, actor) -> false
      true -> Scoping.effective_tier(actor, query) not in [:editor, :admin]
    end
  end

  defp keep_readable(query) do
    walk = %{
      query: query,
      actor: get_in(query.context, [:private, :actor]),
      grant: PreviewGrant.from_context(query.context),
      wanted: wanted(query),
      found: [],
      walked: 0,
      resolved?: false
    }

    case walk(walk, cursor(query)) do
      {:ok, ids} -> Ash.Query.filter(query, id in ^ids)
      {:invalid_cursor, error} -> Ash.Query.add_error(query, error)
      :refused -> Ash.Query.add_error(query, field: :filter, message: @refusal)
    end
  end

  # How many readable links make the page: what it skips, what it shows, and
  # the one more `has_more` is read from. `nil`: all of them.
  defp wanted(%Ash.Query{page: page} = query) when is_list(page) do
    case page[:limit] || query.limit do
      nil -> nil
      limit -> (page[:offset] || query.offset || 0) + limit + 1
    end
  end

  defp wanted(%Ash.Query{limit: nil}), do: nil
  defp wanted(%Ash.Query{} = query), do: (query.offset || 0) + query.limit + 1

  defp cursor(%Ash.Query{page: page}) when is_list(page),
    do: Keyword.take(page, [:after, :before])

  defp cursor(_query), do: []

  defp walk(walk, cursor) do
    case batch(walk.query, cursor) do
      {:ok, %{results: links, more?: more?}} ->
        walk = resolve(walk, links)

        cond do
          enough?(walk) or not more? -> {:ok, settled(walk)}
          walk.walked >= @budget -> :refused
          true -> walk(walk, onward(cursor, links))
        end

      {:error, error} ->
        failed(error)
    end
  end

  # A cursor that does not read is the caller's own, and the read would say so
  # itself: the same error, whatever the links are. Anything else is refused
  # like a walk that ran out, since an error of another shape would say
  # something of the links it failed on.
  defp failed(error) do
    if invalid_cursor?(error) do
      {:invalid_cursor, error}
    else
      Logger.warning("content links could not be walked for a page: #{inspect(error)}")
      :refused
    end
  end

  defp invalid_cursor?(%Ash.Error.Page.InvalidKeyset{}), do: true
  defp invalid_cursor?(%{errors: [_ | _] = errors}), do: Enum.all?(errors, &invalid_cursor?/1)
  defp invalid_cursor?(_error), do: false

  # One round: the next links the read's filter matches, in its order, with
  # what it takes to resolve their ends. A new query, so the read's own hooks
  # are not run again.
  defp batch(query, cursor) do
    links =
      ContentLink
      |> Ash.Query.do_filter(query.filter)
      |> Ash.Query.sort(query.sort)
      |> Ash.Query.select([:id, :org_id, :source_id, :target_id])

    # authorize?: false — the rows are never returned: they are narrowed to
    # the ids whose ends the reader may read, under the read's own tenant.
    CMS.list_content_links(
      query: links,
      page: [limit: @batch] ++ cursor,
      tenant: query.tenant,
      authorize?: false
    )
  end

  # The cursor of the next round: past the last link walked, in the direction
  # the page is read.
  defp onward(cursor, links) do
    if Keyword.has_key?(cursor, :before),
      do: [before: hd(links).__metadata__.keyset],
      else: [after: List.last(links).__metadata__.keyset]
  end

  defp resolve(walk, []), do: walk

  defp resolve(walk, links) do
    readable =
      links
      |> Enum.group_by(& &1.org_id)
      |> Enum.flat_map(fn {org_id, links} ->
        ids = links |> Enum.flat_map(&[&1.source_id, &1.target_id]) |> Enum.uniq()
        ends = LinkEndsReadable.readable_ids(walk.actor, org_id, ids, walk.grant)

        for link <- links,
            MapSet.member?(ends, link.source_id) and MapSet.member?(ends, link.target_id),
            do: link.id
      end)

    %{
      walk
      | found: readable ++ walk.found,
        walked: walk.walked + length(links),
        resolved?: true
    }
  end

  defp enough?(%{wanted: nil}), do: false
  defp enough?(%{wanted: wanted, found: found}), do: length(found) >= wanted

  # A walk that met no link has resolved no end: it re-reads one, so that it
  # takes the round a walk that met one takes.
  defp settled(%{resolved?: false} = walk) do
    LinkEndsReadable.readable_ids(
      walk.actor,
      Accounts.org_id(walk.query.tenant),
      [@nobody],
      walk.grant
    )

    []
  end

  defp settled(%{found: found}), do: found
end
