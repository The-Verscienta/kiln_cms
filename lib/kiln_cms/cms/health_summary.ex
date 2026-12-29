defmodule KilnCMS.CMS.HealthSummary do
  @moduledoc """
  "Is the library rotting?" — one org's content freshness, counted
  (`docs/content-lifecycles.md`).

  `KilnCMS.CMS.HealthSweep` answers the same question for a *scheduler*, and
  deliberately only about the two states worth waking someone for. This answers
  it for a *person* looking at the governance dashboard, so it also counts what
  is merely approaching a deadline — that is the half an editor can act on
  cheaply, before anything is late.

  ## Only the unhealthy rows are read

  The query filters on `health in [:due_soon, :due, :overdue, :expired]`, which
  is an expression calculation and therefore a `WHERE` in Postgres. So a site
  with forty thousand fresh pages reads none of them: the result set is the
  problem list, not the library. That is what makes this cheap enough to compute
  on a page load rather than storing counts that would immediately be wrong.

  ## "Nothing overdue" and "nothing has a cadence" are opposite facts

  A dashboard that renders `0 overdue` for a site that has never set a review
  cadence is stating something false in a reassuring voice. So `in_use?` is
  resolved separately — one bounded existence probe per type — and the panel
  says which of the two it is looking at. Same argument the claims panel makes
  for rendering "off" rather than skipping itself.

  ## Read as the person looking

  Every read runs as `actor` — the dashboard's viewer — under the content
  policies (#1659), so the panel and its export list only records that person
  may read. The governance dashboard is admin-only, and an admin reads every
  record, so the numbers are unchanged; what changed is that this module no
  longer decides that on the caller's behalf.
  """
  import Ash.Expr

  require Ash.Sort
  require Logger

  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.ContentTypes

  # Everything that is not `:fresh`, worst first — the order the dashboard
  # lists them in, and the order that makes `worst/1` a plain `Enum.take`.
  # `worst_first/0` spells the same order out in SQL; change both together.
  @unhealthy [:expired, :overdue, :due, :due_soon]

  # Per type, per call. Well past what a dashboard can usefully show, and the
  # count is reported as "at least" when it is hit rather than quietly
  # understating the problem.
  @per_type_limit 500

  @typedoc """
  `counts` covers every unhealthy state (zeroes included, so a template can
  render the row without deciding what a missing key means). `worst` is the
  most urgent handful across all types.
  """
  @type t :: %{
          in_use?: boolean(),
          truncated?: boolean(),
          counts: %{atom() => non_neg_integer()},
          worst: [
            %{
              type: atom() | String.t(),
              label: String.t(),
              id: Ash.UUID.t(),
              title: String.t(),
              health: atom(),
              due_at: DateTime.t() | nil
            }
          ]
        }

  @doc "Every unhealthy state Kiln reports, worst first."
  @spec unhealthy() :: [atom()]
  def unhealthy, do: @unhealthy

  @doc """
  Summarize one org's content health.

  `worst` is capped at `limit` (default 10) — a dashboard section is a prompt to
  act, not a work queue; the queue is `/editor?health=due` (due and overdue).
  """
  @spec for_org(Ash.UUID.t(), term(), pos_integer()) :: t()
  def for_org(org_id, actor, limit \\ 10) do
    types = ContentTypes.all_for_org(org_id)
    rows = Enum.flat_map(types, &unhealthy_rows(&1, org_id, actor))

    %{
      in_use?: Enum.any?(types, &cadenced?(&1, org_id, actor)),
      truncated?: Enum.any?(types, &(row_count(rows, &1) >= @per_type_limit)),
      counts:
        Map.new(@unhealthy, fn health -> {health, Enum.count(rows, &(&1.health == health))} end),
      worst: rows |> Enum.sort_by(&sort_key/1) |> Enum.take(limit)
    }
  end

  @doc """
  The unhealthy rows as CSV lines, for the dashboard's export.

  Unbounded by `limit` — the export exists precisely because the panel shows ten
  and a compliance officer wants all of them. Still bounded per type by
  `@per_type_limit`, which the panel's own "at least" wording covers.
  """
  @spec csv_rows(Ash.UUID.t(), term()) :: [[String.t() | nil]]
  def csv_rows(org_id, actor) do
    org_id
    |> ContentTypes.all_for_org()
    |> Enum.flat_map(&unhealthy_rows(&1, org_id, actor))
    |> Enum.sort_by(&sort_key/1)
    |> Enum.map(fn row ->
      [
        to_string(row.type),
        row.title,
        to_string(row.health),
        row.due_at && DateTime.to_iso8601(row.due_at),
        row.id
      ]
    end)
  end

  # Worst state first, then soonest-due within it. A `nil` `due_at` (an expiry,
  # which has no review deadline) sorts before dated rows in the same state
  # rather than to the end — it is already the more urgent kind.
  defp sort_key(row) do
    # Unix time, not the struct: tuples of `DateTime`s compare field by field in
    # term order (day before month before year), which is not chronological.
    due = if row.due_at, do: DateTime.to_unix(row.due_at, :microsecond), else: 0

    {Enum.find_index(@unhealthy, &(&1 == row.health)), due}
  end

  defp row_count(rows, ct), do: Enum.count(rows, &(&1.type == ct.type))

  # `sort_key/1`, in SQL, so the per-type limit keeps a type's worst rows rather
  # than whichever ones Postgres reached first (#3353). `health` cannot be sorted
  # on directly: an atom compares as text (`due` < `due_soon` < `expired` …),
  # so the state becomes its rank in `@unhealthy`. NULL `due_at` first, as there.
  #
  # The sort makes Postgres rank every unhealthy row of the type before it
  # returns 500, where an unsorted read could stop at the 500th. That set is the
  # problem list, already filtered; no index can serve it, because `health`
  # depends on `now()`.
  defp worst_first do
    [
      {Ash.Sort.expr_sort(
         cond do
           health == :expired -> 0
           health == :overdue -> 1
           health == :due -> 2
           true -> 3
         end,
         :integer
       ), :asc},
      {:due_at, :asc_nils_first}
    ]
  end

  defp unhealthy_rows(ct, org_id, actor) do
    ct
    |> ContentTypes.list!(
      actor: actor,
      tenant: org_id,
      query: [
        filter: expr(health in ^@unhealthy),
        sort: worst_first(),
        select: [:id, :title],
        load: [:health, :due_at],
        limit: @per_type_limit
      ]
    )
    |> Enum.map(fn record ->
      %{
        type: ct.type,
        label: ct.label,
        id: record.id,
        title: record.title,
        health: record.health,
        due_at: record.due_at
      }
    end)
  rescue
    error ->
      Scoping.raise_unreadable(error)
      # One misbehaving type must not blank the whole panel.
      Logger.warning("Health summary failed for #{inspect(ct.type)}: #{inspect(error)}")
      []
  end

  # Does anything published on this type carry a lifecycle at all? An existence
  # probe, not a count — the panel only needs to know which sentence to write.
  defp cadenced?(ct, org_id, actor) do
    ct
    |> ContentTypes.list!(
      actor: actor,
      tenant: org_id,
      query: [
        filter:
          expr(
            state == :published and
              (not is_nil(effective_review_after_days) or not is_nil(unpublish_at))
          ),
        select: [:id],
        limit: 1
      ]
    )
    |> Enum.any?()
  rescue
    error ->
      Scoping.raise_unreadable(error)
      Logger.warning("Health cadence probe failed for #{inspect(ct.type)}: #{inspect(error)}")
      false
  end
end
