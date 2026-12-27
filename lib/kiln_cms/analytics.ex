defmodule KilnCMS.Analytics do
  @moduledoc """
  Privacy-first content analytics.

  Records aggregate **view counts** and, optionally, **coarse referrer
  categories** per content item — no IP addresses, user agents, cookies,
  raw referrer URLs, or any other personal data, in keeping with the
  project's privacy-first goal. Backed by a single upserting counter row per
  content item (`KilnCMS.Analytics.ContentView`), a per-day bucket
  (`KilnCMS.Analytics.ContentViewDay`) that gives the dashboard its 7d/30d
  trends, and a per-day, per-source bucket (`KilnCMS.Analytics.ReferrerDay`,
  off by default — see `referrers_enabled?/0`) for "where did readers come
  from". All three are written independently and buckets expire on a
  retention window, so their sums diverge — the `ContentView` counter stays
  the source of truth for all-time totals.

  Views are recorded by `KilnCMSWeb.ViewTracking` from both delivery surfaces —
  the rendered site and the headless `/api/content` artifact fetch — so a
  decoupled front end still reports traffic. Read its docs before comparing the
  two: a headless count is an artifact *fetch*, which a caching front end makes
  a floor rather than a census.

  Each recorded view also emits a `[:kiln_cms, :analytics, :view]` telemetry
  event so external sinks (Prometheus, OTLP) can observe view traffic; see
  `docs/observability.md`.

  `KilnCMS.Analytics.Funnel`/`FunnelStep` (#621) are the exception to all of
  the above: admin-authored editorial *definitions*, not recorded traffic —
  the first writable resources in this domain. A funnel's step traffic is
  derived from `ContentViewDay` buckets at read time (#622), never stored.
  """
  use Ash.Domain, otp_app: :kiln_cms

  resources do
    resource KilnCMS.Analytics.ContentView do
      define :record_view, action: :record, args: [:content_type, :content_id]
      define :list_views, action: :top
    end

    resource KilnCMS.Analytics.ContentViewDay do
      define :record_view_day, action: :record, args: [:content_type, :content_id]
      define :views_since, action: :in_window, args: [:since]
    end

    resource KilnCMS.Analytics.ReferrerDay do
      define :record_referrer, action: :record, args: [:content_type, :content_id, :source]
      define :referrers_since, action: :in_window, args: [:since]
    end

    resource KilnCMS.Analytics.SearchQuery do
      define :record_search, action: :record
      define :top_searches, action: :top
      define :zero_result_searches, action: :zero_result
    end

    resource KilnCMS.Analytics.Funnel do
      define :list_funnels, action: :read
      define :get_funnel, action: :read, get_by: [:id]
      define :create_funnel, action: :create
      define :update_funnel, action: :update
      define :destroy_funnel, action: :destroy
    end

    resource KilnCMS.Analytics.FunnelStep do
      define :funnel_steps_for, action: :for_funnel, args: [:funnel_id]
      define :create_funnel_step, action: :create
      define :update_funnel_step, action: :update
      define :destroy_funnel_step, action: :destroy
    end
  end

  # Its own env key rather than one inside `config :kiln_cms, KilnCMS.Analytics`,
  # which is this domain's Spark (`otp_app:`) configuration.
  @system_actor_override :analytics_system_actor_override

  @doc """
  The actor system code reads funnel definitions as (#1659): the experiment
  engine resolving a `:funnel_completion` goal to its funnel's last step —
  `KilnCMS.Experiments.funnel_targets/1` on the delivery path and the
  `:start` guard `KilnCMS.Experiments.Validations.GoalConfigured` — and
  `mix kiln.experiment` resolving `--goal-funnel SLUG`.

  A `KilnCMS.SystemActor`, admitted to the primary `read` of `Funnel` and
  `FunnelStep` only (see `docs/policy-matrix.md`, "The system actor"), rather
  than `authorize?: false`, which would skip every policy on them. No write,
  and none of this domain's traffic resources: a funnel is a definition.

  `subsystem` is the provenance label only (see `KilnCMS.SystemActor`); the
  grant is the same for every caller.
  """
  @spec system(atom()) :: KilnCMS.SystemActor.t() | term()
  def system(subsystem) do
    case Application.fetch_env(:kiln_cms, @system_actor_override) do
      {:ok, actor} -> actor
      :error -> KilnCMS.SystemActor.new(subsystem)
    end
  end

  @doc false
  # Test seam (#1659): run `fun` with `system/1` answering `actor`, so a test
  # can take the grant away and prove each funnel read fails CLOSED rather than
  # filtering to `[]` — which, on the delivery path, would be cached as "no
  # funnel targets" and silently stop every funnel experiment converting.
  # Application env rather than the process dictionary, so the override
  # reaches the cache's courier process — the production shape — and is
  # therefore VM-global: only an `async: false` test may call it. Code that
  # could call it could equally pass any actor it liked.
  @spec with_actor(term(), (-> result)) :: result when result: term()
  def with_actor(actor, fun) do
    Application.put_env(:kiln_cms, @system_actor_override, actor)

    try do
      fun.()
    after
      Application.delete_env(:kiln_cms, @system_actor_override)
    end
  end

  @doc """
  Whether referrer attribution (#619) is enabled — off by default. Read with
  `Application.get_env/3`, never `compile_env`, so an operator can flip
  `KILN_ANALYTICS_REFERRERS` without a rebuild (see `config/runtime.exs`);
  unlike `:view_analytics`'s `retention_days`, this is a plain operator
  switch, not a value baked into an AshOban `where` expression.
  """
  @spec referrers_enabled?() :: boolean()
  def referrers_enabled? do
    Application.get_env(:kiln_cms, :analytics_referrers, [])[:enabled] == true
  end

  @default_low_count_threshold 5

  @doc """
  The low-count suppression threshold (#620): a referrer category below this
  many hits renders — in the dashboard **and** the export — as `"< n"` rather
  than an exact number, because a `(content, source, day, hits: 1)` row can
  describe a single visitor's arrival (design doc, "Where 'aggregate' gets
  thin: low counts"). Runtime-readable like `referrers_enabled?/0`, so an
  operator can tighten or loosen it without a rebuild; defaults to 5.
  """
  @spec low_count_threshold() :: pos_integer()
  def low_count_threshold do
    Application.get_env(:kiln_cms, :analytics_referrers, [])[:low_count_threshold] ||
      @default_low_count_threshold
  end

  @doc """
  Formats a referrer hit count for display or export: the exact integer at or
  above `low_count_threshold/0`, or the string `"< n"` below it. The only
  sanctioned way to surface a referrer count — never read `hits` directly for
  anything a user or an export file will see.

  A true zero is never suppressed: an absent category describes no one — the
  privacy concern is a *small but real* count, not the lack of one.
  """
  @spec suppress_low_count(non_neg_integer()) :: non_neg_integer() | String.t()
  def suppress_low_count(0), do: 0

  def suppress_low_count(hits) do
    threshold = low_count_threshold()
    if hits < threshold, do: "< #{threshold}", else: hits
  end

  @doc """
  The referrer categories, in display order — read off `ReferrerDay`'s own
  `one_of` constraint rather than restated.

  A category list that lives in two places is a category list that will
  eventually disagree, and the failure is silent: a new source would simply
  never appear in a chart or an export, and the suppression arithmetic below
  would be computed over a set that no longer sums to the view total.
  """
  @spec referrer_sources() :: [atom()]
  def referrer_sources do
    KilnCMS.Analytics.ReferrerDay
    |> Ash.Resource.Info.attribute(:source)
    |> Map.fetch!(:constraints)
    |> Keyword.fetch!(:one_of)
  end

  @doc """
  Decide what a whole referrer breakdown may show, given `totals` — a map of
  `source => hits` for **one** content item over one span (#620, #777).

  Read the warning below before treating this as a privacy guarantee.

  Returns one `{source, hits, display}` per category in `referrer_sources/0`
  order, including categories with no hits: a zero-hit source still needs a
  place, or its absence reads as "we don't track this" rather than "nobody
  arrived this way" — and, more importantly, it is a candidate partner below.

  ## Complementary suppression, and the equation it has to defeat

  Every classified arrival writes exactly one referrer hit alongside its view
  (`KilnCMSWeb.ViewTracking`'s private `record/4`), so these categories sum to
  the item's own view total — which both the dashboard and the export publish
  **exactly**, right beside them. That equation is what suppression here has to
  survive, and #620's first version did not:

  > #### The version this replaced {: .warning}
  >
  > It suppressed one partner, chosen as the **smallest** of the other
  > categories. That is precisely what made the partner predictable: the
  > smallest is bounded above by every published exact, and it is not naturally
  > low, so it is `0` or at least the threshold. One equation plus those two
  > constraints usually pins the pair — and whenever the residual falls below
  > the threshold, the partner *must* be zero, which recovers the hidden count
  > exactly (#1073). Brute force found `direct: 3, rest zero` and
  > `direct: 2, search: 40, social: 50, other: 60` each admitting exactly one
  > consistent assignment.

  Two changes close it.

  **The partner is the largest of the others, not the smallest.** A partner
  chosen as the maximum is bounded *below* by every published exact and
  unbounded above, so the residual splits many ways instead of one. It costs
  the breakdown its biggest category, which is the price of the biggest hiding
  place.

  **When the split is still unique, the whole breakdown goes.** Some
  breakdowns have nowhere to hide — `direct: 3` with four genuine zeros is
  three views total, and no choice of partner makes three ambiguous. Those are
  published as five `"hidden"` values, and so are the breakdowns of a handful
  of views spread one or two to a category (below), whose partial form would
  have been ambiguous: an all-hidden form needs company too.

  `ambiguous?/3` decides between partial and whole by counting the assignments
  a reader who knows this algorithm could construct. Knowing the rule gains
  them nothing about a *partial* publication: one is only emitted when that
  count is at least two (#2752 found a gap in that count, closed below).

  ## An all-hidden breakdown (#2981)

  Five `"hidden"` values are a publication too. The reader who knows this
  algorithm holds the view total and the five labels, and their candidates are
  every breakdown with that total the algorithm would also have hidden whole;
  a category is recovered when it takes one value across all of them. Before
  #2981, at a threshold of 5 a total of 5 was hidden whole only as five 1s —
  one candidate, every category pinned.

  So a breakdown is also hidden whole when every category but at most one is
  naturally low **and** the view total is no more than the number of
  categories. At a threshold of 5 and a total of 5 that adds the twenty
  arrangements of `2, 1, 1, 1, 0`, and each category then takes 0, 1 or 2
  across the 21 candidates.

  This rule was **found by enumeration, not derived**. Searches while it was
  written (thresholds 2–20, view totals up to 50, with five categories, and
  with four or six) found no all-hidden publication that leaves any category a
  single value, and no partial publication that leaves a suppressed category a
  single *nonzero* value. With three categories it would not hold (`2, 2, 2`
  at a threshold of 3 is pinned), so a change to `referrer_sources/0` means
  re-running a search that wide. The committed sweep (`slow_sweep` tag, see
  the referrer suppression test) covers thresholds 2–20 with four to six
  categories, bounded at view totals of 40, 30 and 20 for four, five and six
  categories; the original search went to 50.
  `test/kiln_cms/analytics/referrer_suppression_test.exs` checks the same
  property over `referrer_sources/0` for thresholds 2, 3, 5 and 10 and totals
  up to the threshold plus four. That bound caps the default run's cost; it is
  not where the tightest classes sit (at a threshold of 10 they sit below it).
  The wide search is in the same file behind a tag, through
  `suppress_referrer_group/2`, and is re-run with:

      mix test --only slow_sweep test/kiln_cms/analytics/referrer_suppression_test.exs

  The cost falls on tiny days: simulating item-days that average one to ten
  views over a typical mix of sources, 0.1–4.1% of them move from a partial
  publication to hidden whole; at thirty views a day, none do.

  > #### One item, one completed day, and nothing wider {: .warning}
  >
  > Everything above protects a breakdown **on its own**, so it is only ever
  > run on one content item's one completed UTC day. Kiln publishes several
  > figures of overlapping traffic: a span on the dashboard and one breakdown
  > per day in the export, the site chart beside an item's bars, seven days
  > beside thirty. While each of those was suppressed from its own raw sum, a
  > reader holding two of them could difference one against the other to
  > recover a count both suppressed (#2989). So a figure wider than one
  > item-day is never decided here: `derive_referrer_group/1` derives it from
  > the per-day *displays*. And only completed days are published
  > (`last_published_referrer_day/0`), so nobody can read today's bucket twice
  > as it fills.

  > #### What this still does not do {: .neutral}
  >
  > It does not make a suppressed count unknowable — it makes it *not uniquely
  > determined*. A `"< n"` category still announces its own range, and where
  > the residual admits only the four values that range already published, the
  > breakdown is published as-is: nothing was learned that the label did not
  > already say. Likewise a `"hidden"` partner can be provably `0` when the
  > lows already account for the residual, which tells the reader no more than
  > a published `0` would: nobody arrived that way.

  ## A source this release does not know

  A row a newer release wrote may name a category this one has no name for
  (`KilnCMS.Types.UnknownAtom`, #3508). It gets no line of its own, and
  without one the categories no longer sum to the view total: publishing the
  rest would hand its count to anyone who subtracts them. So hits under such a
  source hide the whole breakdown.

  ## The three display values

    * an integer — the exact count, at or above the threshold (or a true zero,
      which describes nobody and is never suppressed)
    * `"< n"` — naturally below the threshold
    * `"hidden"` — suppressed as a complement. Deliberately *not* `"< n"`: its
      real value can be at or above the threshold, so that label would be false.
  """
  @spec suppress_referrer_group(%{
          optional(atom() | KilnCMS.Types.UnknownAtom.t()) => non_neg_integer()
        }) ::
          [{atom(), non_neg_integer(), non_neg_integer() | String.t()}]
  def suppress_referrer_group(totals), do: suppress_referrer_group(totals, referrer_sources())

  @doc """
  `suppress_referrer_group/1` over an explicit category list instead of
  `referrer_sources/0`.

  Nothing publishes through this arity: the dashboard (through
  `published_referrer_cells/2`) and the export call
  `suppress_referrer_group/1`, which is this function with the live list. It
  exists so the exhaustive search described there can vary the number of
  categories without changing the schema (#3123).
  """
  @spec suppress_referrer_group(
          %{optional(atom() | KilnCMS.Types.UnknownAtom.t()) => non_neg_integer()},
          [atom()]
        ) ::
          [{atom(), non_neg_integer(), non_neg_integer() | String.t()}]
  def suppress_referrer_group(totals, sources) do
    if unlisted_hits?(totals, sources),
      do: Enum.map(sources, &{&1, Map.get(totals, &1, 0), "hidden"}),
      else: suppress_listed(totals, sources)
  end

  # Hits under a source outside `sources`: one a newer release recorded
  # (#3508, an `UnknownAtom`). See "A source this release does not know" above.
  defp unlisted_hits?(totals, sources),
    do: Enum.any?(totals, fn {source, hits} -> hits > 0 and source not in sources end)

  defp suppress_listed(totals, sources) do
    threshold = low_count_threshold()
    raw = Enum.map(sources, fn source -> {source, Map.get(totals, source, 0)} end)
    natural = for {source, hits} <- raw, hits > 0 and hits < threshold, do: source

    cond do
      # Nothing is small, so nothing needs hiding and the equation reveals
      # nothing anyone could not already read off the chart.
      natural == [] ->
        Enum.map(raw, fn {source, hits} -> {source, hits, hits} end)

      # A handful of views spread one or two apiece: hidden whole even when a
      # partial form would be ambiguous, so the all-hidden form has company
      # (#2981 — see "An all-hidden breakdown" above).
      spread_thin?(raw, natural) ->
        Enum.map(raw, fn {source, hits} -> {source, hits, "hidden"} end)

      ambiguous?(raw, natural ++ List.wrap(partner(raw, natural)), threshold) ->
        partial(raw, partner(raw, natural))

      # Nowhere to hide: every zero published is one unknown removed from an
      # equation that already has only one. The whole breakdown goes, zeros
      # included — a published `0` is not a courtesy here, it is a term.
      true ->
        Enum.map(raw, fn {source, hits} -> {source, hits, "hidden"} end)
    end
  end

  @doc """
  The last UTC day whose referrer breakdowns may be published: yesterday (#2989).

  Today's buckets are still filling, and counts only grow. Two reads of the same
  day, each suppressed on its own, can be differenced to pin the arrivals in
  between. A completed day never changes again, so every read of it sees the
  same breakdown. Today's arrivals appear tomorrow.
  """
  @spec last_published_referrer_day() :: Date.t()
  def last_published_referrer_day, do: Date.add(Date.utc_today(), -1)

  @doc """
  Decide every `(day, content item)` referrer breakdown in `buckets`, keeping
  completed days only: those on or before `last_day`, which defaults to
  `last_published_referrer_day/0`.

  `buckets` are rows with `:day`, `:content_type`, `:content_id`, `:source` and
  `:hits`, as `ReferrerDay`'s reads return them. Returns one
  `{{day, content_type, content_id}, breakdown}` pair per item-day, where
  `breakdown` is `suppress_referrer_group/1`'s output for that cell. These cells
  are the only thing referrer suppression decides. Anything wider is
  `derive_referrer_group/1` over them.
  """
  @spec published_referrer_cells([map()], Date.t()) :: [
          {{Date.t(), String.t(), Ecto.UUID.t()},
           [{atom(), non_neg_integer(), non_neg_integer() | String.t()}]}
        ]
  def published_referrer_cells(buckets, last_day \\ last_published_referrer_day()) do
    buckets
    |> Enum.filter(&(Date.compare(&1.day, last_day) != :gt))
    |> Enum.group_by(&{&1.day, &1.content_type, &1.content_id}, &{&1.source, &1.hits})
    |> Enum.map(fn {key, hits} -> {key, suppress_referrer_group(Map.new(hits))} end)
  end

  @doc """
  The referrer figure for a set of item-day breakdowns: a span, a site-wide
  total, anything wider than one cell (#2989).

  `cells` is a list of `suppress_referrer_group/1` outputs, one per item-day.
  Each category is the **sum of its displays** when every cell shows it as an
  integer, and `"hidden"` otherwise. A cell showing `"< n"` or `"hidden"` makes
  the wider figure `"hidden"`, never `"< n"`, because the sum can be any size.
  No cells at all is a zero in every category.

  ## Why the displays, not the raw hits

  Suppressing a raw sum publishes a second decision about the same arrivals,
  and the two can be differenced. Day 1 `other: 1` and day 2 `other: 4` are
  each hidden in the export, but a span suppressed from its raw sum showed
  `other: 5` exactly, which pins both days. The same subtraction worked between
  the site chart and an item's bar, between seven days and thirty, and between
  two overlapping exports.

  A figure computed only from what the per-day breakdowns already publish can
  tell a reader nothing those breakdowns did not: every candidate the per-day
  publications admit gives the same wider figure. So any combination of these
  figures is as safe as one breakdown on its own, which is what
  `suppress_referrer_group/1` guarantees.
  `test/kiln_cms/analytics/referrer_differencing_test.exs` brute-forces that
  claim, and shows the raw-sum version it replaced failing it.

  The cost falls on small sites: one day with a suppressed category hides that
  category for the whole span. The raw `hits` in each cell are ignored, and the
  result carries none.
  """
  @spec derive_referrer_group([[{atom(), non_neg_integer(), non_neg_integer() | String.t()}]]) ::
          [{atom(), non_neg_integer() | String.t()}]
  def derive_referrer_group(cells), do: derive_referrer_group(cells, referrer_sources())

  @doc """
  `derive_referrer_group/1` over an explicit category list instead of
  `referrer_sources/0`, for the same reason `suppress_referrer_group/2` exists.
  """
  @spec derive_referrer_group(
          [[{atom(), non_neg_integer(), non_neg_integer() | String.t()}]],
          [atom()]
        ) :: [{atom(), non_neg_integer() | String.t()}]
  def derive_referrer_group(cells, sources) do
    Enum.map(sources, fn source ->
      displays = for cell <- cells, {^source, _hits, display} <- cell, do: display

      if Enum.all?(displays, &is_integer/1),
        do: {source, Enum.sum(displays)},
        else: {source, "hidden"}
    end)
  end

  # Every category but at most one is naturally low, and the view total is no
  # more than the number of categories. Found by enumeration, not derived — read
  # "An all-hidden breakdown" in `suppress_referrer_group/1`'s doc before
  # changing it.
  defp spread_thin?(raw, natural) do
    total = raw |> Enum.map(&elem(&1, 1)) |> Enum.sum()
    length(natural) >= length(raw) - 1 and total <= length(raw)
  end

  # The naturally-low ones by their own range, the partner as `"hidden"`,
  # everything else exactly.
  defp partial(raw, forced) do
    Enum.map(raw, fn {source, hits} ->
      display = if source == forced, do: "hidden", else: suppress_low_count(hits)
      {source, hits, display}
    end)
  end

  # The LARGEST of the categories that are not naturally low — see the
  # moduledoc. `nil` when every category is naturally low or zero, in which
  # case the naturally-low ones are the whole suppressed set.
  defp partner(raw, natural) do
    raw
    |> Enum.reject(fn {source, _hits} -> source in natural end)
    |> case do
      [] -> nil
      candidates -> candidates |> Enum.max_by(fn {_source, hits} -> hits end) |> elem(0)
    end
  end

  @doc """
  Whether more than one assignment of the suppressed categories is consistent
  with everything published beside them (#1073).

  Public so a test can brute-force against it rather than trusting the
  arithmetic below — which is the only way this claim has ever been checked
  honestly.

  What a reader knows, given they know the algorithm:

    * the view total, published exactly beside the breakdown, and the exact
      value of every category that is not suppressed
    * a `"< n"` category holds `1..n-1` — it says so
    * the `"hidden"` partner is the largest of the categories that are not
      naturally low, so it is at least every published exact, and being not
      naturally low it is `0` or at least the threshold
    * ties go to the **first** largest in `referrer_sources/0` order, so the
      partner is strictly greater than every published exact listed before it
    * so the partner can be `0` only when every published exact is `0` *and*
      none is listed before it — a published `5` beside it rules out `0` (#2752)

  Counted rather than reasoned about: the naturally-low categories range over
  a small interval each, so their sum is enumerable, and the partner is then
  determined. Saturating at two, because "more than one" is the whole question.
  """
  @spec ambiguous?([{atom(), non_neg_integer()}], [atom()], pos_integer()) :: boolean()
  def ambiguous?(raw, suppressed, threshold) do
    hidden = for {source, hits} <- raw, source in suppressed, do: hits
    residual = Enum.sum(hidden)

    low_count = Enum.count(hidden, &(&1 > 0 and &1 < threshold))
    fits = partner_bounds(raw, suppressed, threshold)

    low_count
    |> sums(threshold - 1)
    |> Enum.reduce_while(0, fn {sum, ways}, total ->
      cond do
        not partner_fits?(fits, residual - sum) -> {:cont, total}
        total + ways >= 2 -> {:halt, 2}
        true -> {:cont, total + ways}
      end
    end)
    |> Kernel.>=(2)
  end

  # What the partner may hold, as `partner/2` would have chosen it. `:none`
  # when nothing suppressed is the partner (every suppressed category is
  # naturally low); otherwise `{zero?, floor}`: whether `0` is possible, and
  # the least positive value. A published exact before the partner in source
  # order lost the `max_by` tie-break, so the partner is strictly above it; one
  # after it may equal it. `0` needs every published exact to be `0` and none
  # before it — a published zero ahead of it would have won the tie (#2752).
  defp partner_bounds(raw, suppressed, threshold) do
    partner_at =
      Enum.find_index(raw, fn {source, hits} ->
        source in suppressed and not (hits > 0 and hits < threshold)
      end)

    if partner_at do
      {before, [_partner | rest]} = Enum.split(raw, partner_at)
      before = for {source, hits} <- before, source not in suppressed, do: hits
      rest = for {source, hits} <- rest, source not in suppressed, do: hits

      zero? = before == [] and Enum.all?(rest, &(&1 == 0))
      floor = Enum.max([threshold | rest ++ Enum.map(before, &(&1 + 1))])
      {zero?, floor}
    else
      :none
    end
  end

  # With no partner in the suppressed set the naturally-low values must sum to
  # the residual exactly; with one, it takes up the slack and must itself be a
  # value the algorithm could have produced.
  defp partner_fits?(:none, slack), do: slack == 0
  defp partner_fits?({zero?, floor}, slack), do: (zero? and slack == 0) or slack >= floor

  # `{sum, ways}` for `count` parts each in `1..max`, by the obvious DP.
  # Bounded by `count <= length(referrer_sources())` and `max = threshold - 1`,
  # so this is a few thousand steps at the most generous threshold anyone would
  # set — and the whole thing is skipped when nothing is naturally low.
  defp sums(0, _max), do: [{0, 1}]

  defp sums(count, max) do
    2..count//1
    |> Enum.reduce(one_part(max), fn _n, acc -> add_part(acc, max) end)
    |> Enum.sort()
  end

  defp add_part(sums, max) do
    Enum.reduce(sums, %{}, fn {sum, ways}, next ->
      Enum.reduce(1..max//1, next, &Map.update(&2, sum + &1, ways, fn w -> w + ways end))
    end)
  end

  defp one_part(max), do: Map.new(1..max//1, &{&1, 1})
end
