defmodule KilnCMS.Events.Sweep do
  @moduledoc """
  Re-computes `next_occurrence_at` for rows whose occurrence has gone by (#766).

  The other half of `KilnCMS.Events.Index`, which has the argument for why the
  value is stored at all. A recurring event's next occurrence changes **without
  the record ever being written** — nobody edits a weekly gig on a Tuesday
  night — so a materialized sort key needs something to advance it. This is that
  something.

  ## What it visits, and why that set is small

  Only rows where `next_occurrence_at < ` the day anchor
  (`KilnCMS.Events.Index.anchor/1`). Everything else is already correct:

    * a value **in the future** is right by construction — "the next occurrence
      at or after T" does not move until T reaches it — for one recurrence
      engine version; a release that changes the expansion bumps
      `KilnCMS.Events.Recurrence.engine_version/0`, and the boot backfill
      (`KilnCMS.Events.BackfillWorker`) re-runs over every row;
    * a `nil` is terminal, because the materialization horizon is a decade
      rather than a rolling window (again, `Events.Index` has the argument). A
      `nil` meaning "nothing within 400 days" would have made this sweep a scan
      of the entire past archive, every run, forever.

  So the working set is "events that finished since the last run", which for an
  hourly schedule is a handful of rows on a busy site and none on most.

  ## It pages with a keyset, oldest first

  Each pass reads the next batch of stale rows after the last one the previous
  pass saw, ordered by `(next_occurrence_at, id)`. A row it advances leaves the
  filter anyway; a row it could NOT advance (a write that errored) is simply
  behind the cursor, so the next pass moves on to the rows after it (#3352).
  Draining the same query instead (no cursor) stopped the moment a pass wrote
  nothing, so 200 unwritable rows at the front halted every run there and the
  rows behind them were never reached. Ties on the timestamp are why `id` is
  in the key.

  `@max_passes` bounds one run: at most `@max_passes` × the batch rows per type.
  What is left is picked up by the next run, which starts from the front again,
  and the log line says the cap was hit.

  ## The write is `:set_next_occurrence`, never `:update`

  A schedule-driven write over rows nobody touched must not cut a history
  version, emit an `updated` webhook, re-fire artifacts or bump `lock_version` —
  the last of which would turn an open editor's next save into a `StaleRecord`
  because a gig ended. The action, its exclusion from PaperTrail, and its entry
  in `KilnCMS.CMS.Changes.AnchorVersion`'s versionless list are all that.

  Drafts are swept alongside published rows: the value has to be right at the
  moment something is published, not an hour after.
  """

  import Ash.Expr

  require Logger

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Events.Index

  @batch 200
  @max_passes 50

  @doc """
  Sweep every organization. Returns the number of rows advanced.
  """
  @spec run(keyword()) :: non_neg_integer()
  def run(opts \\ []) do
    KilnCMS.Accounts.list_org_ids()
    |> Enum.map(&run_org(&1, opts))
    |> Enum.sum()
  end

  @doc """
  Sweep one organization's event-shaped types. Returns the number of rows
  advanced.

  `:now` pins the clock (tests); `:batch` sizes each pass.
  """
  @spec run_org(Ash.UUID.t(), keyword()) :: non_neg_integer()
  def run_org(org_id, opts \\ []) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    anchor = Index.anchor(now)
    batch = Keyword.get(opts, :batch, @batch)

    # EVERY type, not `Events.calendar_types/1`. A type that is no longer
    # event-shaped is precisely the one holding rows nothing else will ever
    # correct: deleting a `datetime_range` field drops the type out of
    # `calendar_types/1`, and its rows would then keep a stale sort key
    # indefinitely — visible in the index of whatever type still has one, since
    # the window filter is on the column, not on the type's shape.
    # `Index.next_occurrence_at/3` answers `nil` for a document with no
    # schedule, which is exactly the correction those rows need.
    #
    # The cost of asking a non-event type is one index probe returning nothing:
    # the column is NULL on every row it has, and the index is partial on NOT
    # NULL, so there is no scan to do.
    org_id
    |> ContentTypes.all_for_org()
    |> Enum.map(&sweep_type(&1, org_id, anchor, batch))
    |> Enum.sum()
  end

  defp sweep_type(descriptor, org_id, anchor, batch) do
    {_cursor, advanced} =
      Enum.reduce_while(1..@max_passes, {:start, 0}, fn pass, {cursor, advanced} ->
        case stale(descriptor, org_id, anchor, cursor, batch) do
          [] ->
            {:halt, {cursor, advanced}}

          records ->
            written = Enum.count(records, &advance(&1, org_id, anchor))
            continue(pass, records, written, advanced, batch, descriptor, org_id)
        end
      end)

    advanced
  end

  # A short batch is the end of the stale rows. A full one moves the cursor past
  # its last row, advanced or not: a row `advance/3` could not write has already
  # been logged and is left for the next run, and it must not hold back the rows
  # behind it (#3352).
  defp continue(pass, records, written, advanced, batch, descriptor, org_id) do
    last = List.last(records)
    cursor = {last.next_occurrence_at, last.id}

    cond do
      length(records) < batch ->
        {:halt, {cursor, advanced + written}}

      pass == @max_passes ->
        Logger.warning(
          "occurrence sweep: hit the #{@max_passes}-pass cap on #{descriptor.type} in " <>
            "#{org_id}; the remainder is left for the next run"
        )

        {:halt, {cursor, advanced + written}}

      true ->
        {:cont, {cursor, advanced + written}}
    end
  end

  defp stale(descriptor, org_id, anchor, cursor, batch) do
    # authorize?: false — a system job that must see drafts and audience-gated
    # events too: a value that is only correct for public rows is wrong the
    # moment one is published.
    ContentTypes.list!(descriptor,
      authorize?: false,
      tenant: org_id,
      query: [
        filter: stale_filter(anchor, cursor),
        # Oldest first, so a long backlog is worked through in a defensible
        # order rather than whichever rows Postgres happened to return; `id`
        # breaks ties so the keyset neither skips nor repeats a row.
        sort: [next_occurrence_at: :asc, id: :asc],
        limit: batch,
        select: Index.refresh_fields(descriptor)
      ]
    )
  end

  defp stale_filter(anchor, :start), do: expr(next_occurrence_at < ^anchor)

  defp stale_filter(anchor, {at, id}) do
    expr(
      next_occurrence_at < ^anchor and
        (next_occurrence_at > ^at or (next_occurrence_at == ^at and id > ^id))
    )
  end

  # Every row here was selected BECAUSE its value has passed, so `refresh/3`'s
  # skip can never fire: the recomputed value is at or after the anchor, or nil,
  # and either way it differs from the stale one. `:unchanged` would therefore
  # be a contradiction — and it is counted as "not advanced", which the keyset
  # in `continue/7` steps past like any other row it could not write.
  defp advance(record, org_id, anchor) do
    case Index.refresh(record, org_id, anchor) do
      {:written, _next} ->
        true

      # One unwritable row must not abandon the batch: the rest of the site's
      # listing is still wrong until they are advanced, and the next run picks
      # this one up again.
      other ->
        Logger.warning("occurrence sweep: #{record.id} not advanced: #{inspect(other)}")
        false
    end
  end
end
