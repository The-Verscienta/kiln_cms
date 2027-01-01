defmodule KilnCMS.CMS.Releases do
  @moduledoc """
  Go-live and rollback for content releases (#500) — the part that actually
  moves content.

  ## The transaction is the feature

  A release publishes N items through the **normal** per-item actions
  (`:publish` / `:unpublish` on `KilnCMS.CMS.Content`), because those actions are
  what carry the state machine, version history, the tamper-evident audit chain,
  the artifact re-fire wave and the webhook fan-out. Reimplementing publishing
  here would produce content that is live but has none of that.

  Every one of those side effects is a **database write** — `NotifyWebhooks`
  records ledger rows and inserts an Oban job, `FireArtifacts` inserts an Oban
  job, automation dispatch inserts an Oban job, `Governance.Chain` writes anchor
  rows — and Oban shares `KilnCMS.Repo`. Nothing on the publish path makes a
  synchronous HTTP or object-store call; the POSTs and renders are jobs that only
  become visible on commit.

  So one `Repo.transaction` around all N items is genuinely all-or-nothing: item
  7 failing rolls back items 1–6 **and** the webhooks, fires and automation jobs
  they queued. No observer ever sees a half-live campaign, which is the promise
  the issue makes. The release lands in `:failed` naming the item that broke, and
  the site is exactly as it was.

  The cost is honest and worth stating: one long-running transaction holding row
  locks on every item for the duration. Two things bound it — `max_items/0` caps
  how large a release can get, and `transaction_timeout_ms/0` caps how long the
  go-live may run, checked between items by `check_deadline!/2`. (The bound is
  ours, not the database's: the `:timeout` option on `Repo.transaction/2` only
  covers BEGIN/COMMIT/ROLLBACK, never the callback — see
  `transaction_timeout_ms/0`.) Both are configurable per install:

      config :kiln_cms, KilnCMS.CMS.Releases,
        max_items: 500,
        transaction_timeout_ms: 120_000

  ## Already-true items are skipped, not failed

  If an editor publishes a page by hand before the release fires, the item's
  desired end state already holds. Failing the whole release for that would be
  pedantic and would strand a launch at 09:00 over a no-op. Such items are marked
  `:skipped` — recorded, visible in the console, and deliberately **not** touched
  by a later rollback, because the release did not put them there.

  A genuinely impossible transition (an archived record, a trashed one, a content
  type that no longer exists) is a real failure and aborts the release.

  ## Rollback

  Rollback restores each `:applied` item's captured `prior_state` and, where the
  record has since drifted, `prior_version_id` — in reverse order, in one
  transaction, with the same all-or-nothing guarantee. See `roll_back/1`.

  ## Notifications

  Ash drops a resource's notifications for any action running inside a
  transaction it did not open, so every write here asks for them back
  (`notifying/1`) and replays them on commit. Four internal writes still don't,
  because the publish path's own hooks make them rather than us:
  `Page.set_published_version_id`, `HistoryAnchor.create`,
  `PublishedArtifact.destroy`, and the `WebhookDelivery` rows
  `Webhooks.dispatch/3` records — each logged as "Missed 1 notifications".

  That reads like a gap and isn't one (#838). Only resources declaring
  `graphql.subscriptions` get a notifier at all (`AshGraphql.Resource.Transformers.Subscription`),
  and `HistoryAnchor`, `PublishedArtifact` and `WebhookDelivery` declare none —
  their notifications have no consumer in this codebase, in or out of a
  transaction. `set_published_version_id` is an `:update` on a subscribed
  resource, so it would emit; but it is a redundant second event for a record
  whose `:publish` notification IS delivered, and here the pointer is already
  committed when that publish event fires. A subscriber re-reading on it sees
  the final state — strictly better ordering than the normal path, where the
  pointer lands in a second event *after* the first.

  The items' `after_transaction` hooks are the other half of the same problem:
  they run inside this transaction, before it commits. What they must not do
  early — broadcast, notify, anchor, evict — they hand to `KilnCMS.AfterCommit`,
  which runs it after the commit and drops it on a rollback. See `held/1`.
  """
  require Logger

  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.AfterCommit
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.RestoreVersion
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.WorkingCopy
  alias KilnCMS.Repo
  alias KilnCMS.Webhooks

  # A release of a few hundred items renders and re-fires nothing synchronously
  # (all of that is queued), but it does run N publish transactions' worth of
  # writes back to back. Two minutes is far above any realistic release and far
  # below "a stuck worker holds locks all afternoon".
  @default_transaction_timeout_ms :timer.minutes(2)

  # Generous on purpose: a site-wide migration release is a real use, and the
  # cap exists to stop unbounded accidental growth (a "select all" over a large
  # library), not to impose an editorial style. Comfortably inside the timeout
  # above — each item is a handful of writes, everything expensive is queued.
  @default_max_items 500

  @doc """
  The most items a release may hold. Configure with

      config :kiln_cms, KilnCMS.CMS.Releases, max_items: 500

  Enforced at add time by `KilnCMS.CMS.Validations.ReleaseWithinSizeLimit`.
  """
  @spec max_items() :: pos_integer()
  def max_items, do: config(:max_items, @default_max_items)

  @doc """
  How long a go-live or rollback may hold its transaction open. Configure with

      config :kiln_cms, KilnCMS.CMS.Releases, transaction_timeout_ms: 120_000

  Enforced by `deadline/0` and checked between items — **not** by the `:timeout`
  passed to `Repo.transaction/2`, which does not do what its name suggests here.
  `DBConnection` applies that option to the `BEGIN`, `COMMIT` and `ROLLBACK`
  statements only; the callback itself is invoked as a bare `fun.(conn)` with no
  timer, and the queries inside it carry the repo's own default rather than
  inheriting this one. So the option alone would let a release hold row locks on
  every one of its items indefinitely while the moduledoc promised a two-minute
  bound.
  """
  @spec transaction_timeout_ms() :: pos_integer()
  def transaction_timeout_ms,
    do: config(:transaction_timeout_ms, @default_transaction_timeout_ms)

  @doc """
  A monotonic instant `transaction_timeout_ms/0` from now, for `deadline_left/1`.

  Monotonic on purpose: a release must not run longer (or shorter) because NTP
  stepped the wall clock mid-launch.
  """
  @spec deadline() :: integer()
  def deadline, do: System.monotonic_time(:millisecond) + transaction_timeout_ms()

  @doc "Milliseconds left before `deadline`, negative once it has passed."
  @spec deadline_left(integer()) :: integer()
  def deadline_left(deadline), do: deadline - System.monotonic_time(:millisecond)

  defp config(key, default),
    do: :kiln_cms |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)

  @typedoc "Why an item cannot be applied, or that it needs no work."
  @type classification ::
          :apply | {:skip, :already_in_state} | {:error, String.t()}

  @doc """
  PubSub topic a release's console page listens on for its worker's verdict.

  Go-live runs off-request, so the page that started it has nothing to re-read
  at the moment it starts — the claim commits microseconds before the worker
  does any work. Without this the console renders "Publishing" and stays there.
  """
  @spec topic(Ash.UUID.t()) :: String.t()
  def topic(release_id), do: "content_release:#{release_id}"

  # Broadcast AFTER the outcome is written, never before. A subscriber's only
  # reaction is to re-read the release, so announcing while the row still says
  # `:publishing` tells the console to fetch the state it already has — and it
  # then sits on "Publishing" forever, which is the exact failure this PubSub
  # hop exists to prevent.
  defp announce(release) do
    Phoenix.PubSub.broadcast(KilnCMS.PubSub, topic(release.id), {:release_finished, release.id})
    release
  end

  @doc """
  Publish every pending item in `release`, atomically.

  Returns `{:ok, release}` with the release marked `:published`, or
  `{:error, reason}` with it marked `:failed` and nothing changed on the site.
  `{:error, :abandoned}` is the same rollback when an admin's `:abandon` took
  the release out of `:publishing` while this ran (#3075): nothing shipped, the
  abandon already recorded the outcome, and it is not an error to alert on.
  Expects the release to have been claimed already (state `:publishing` — see
  `ContentRelease`'s `:start` and `:start_scheduled`), which is what stops the
  minute cron from starting the same release twice.

  Inside its transaction, before marking the release published, it re-lists
  the `:pending` items (#2740). One it never read fails the release, with
  nothing changed, rather than shipping without it.
  """
  @spec publish(struct()) :: {:ok, struct()} | {:error, :abandoned | term()}
  def publish(%{state: :publishing} = release) do
    actor = triggering_actor(release)
    opts = release |> system_opts() |> with_task_settings(release)
    items = pending_items(release, opts)

    case run_transaction(fn -> apply_all(release, items, actor, opts) end) do
      {:ok, {published, notifications}} ->
        Ash.Notifier.notify(notifications)
        {:ok, announce(published)}

      {:error, reason} ->
        result = fail(release, items, reason, opts)
        announce(release)
        result
    end
  end

  def publish(%{state: state}), do: {:error, {:unexpected_state, state}}

  @doc """
  Undo a published release: restore every `:applied` item's prior published
  version and workflow state, in reverse order, in one transaction.

  `:skipped` items are left alone — the release didn't change them. Returns
  `{:ok, release}` with the release `:rolled_back`, or `{:error, reason}` with it
  returned to `:published` and nothing changed. `{:error, :abandoned}` when an
  admin's `:abandon` released the claim while it ran, as for `publish/1`.
  """
  @spec roll_back(struct()) :: {:ok, struct()} | {:error, :abandoned | term()}
  def roll_back(%{state: :rolling_back} = release) do
    actor = triggering_actor(release)
    opts = system_opts(release)

    items =
      release
      |> applied_items(opts)
      |> Enum.reverse()

    case run_transaction(fn -> undo_all(release, items, actor, opts) end) do
      {:ok, {rolled_back, notifications}} ->
        Ash.Notifier.notify(notifications)
        {:ok, announce(rolled_back)}

      {:error, reason} ->
        {item_id, message} = describe_failure(reason, items)

        marked =
          CMS.mark_release_rollback_failed(
            release,
            %{failure_reason: message, failed_item_id: item_id},
            opts
          )

        outcome = abort_outcome(marked, release, "rollback", message, reason)
        announce_failure(marked, release, items, "rollback")

        announce(release)
        outcome
    end
  end

  def roll_back(%{state: state}), do: {:error, {:unexpected_state, state}}

  @doc """
  What each of `release`'s pending items would do if it went live right now, as
  `{item, classification}` pairs.

  Read-only, and the same classifier the go-live transaction uses — so the
  console's readiness panel and the worker can never disagree about whether a
  release is publishable.
  """
  @spec readiness(struct(), keyword()) :: [{struct(), classification()}]
  def readiness(release, opts \\ []) do
    opts = readiness_opts(release, opts)
    items = pending_items(release, opts)
    records = resolve_records(items, opts)

    Enum.map(items, fn item -> {item, classify_resolved(item, Map.get(records, item.id))} end)
  end

  # A caller that supplies an actor gets AUTHORIZED reads — of the items and of
  # the content alike. `Keyword.merge` alone once got this wrong: the caller
  # never passes `:authorize?`, so `authorize?: false` from the system options
  # always survived, and the console's readiness panel reported the workflow
  # state of content the reader's own policies hide. The system actor in
  # `system_opts/1` is replaced by the caller's here, so `content_opts/1` sees
  # a person and leaves the content reads authorized.
  defp readiness_opts(release, opts) do
    if Keyword.has_key?(opts, :actor),
      do: Keyword.put_new(opts, :tenant, release.org_id),
      else: Keyword.merge(system_opts(release), opts)
  end

  # One read per content TYPE, not per item. The console recomputes readiness on
  # mount and after every click, so a fifty-post release was fifty queries a
  # render. The go-live transaction still reads each record individually — there
  # it needs the freshest possible row, one at a time, right before it writes.
  defp resolve_records(items, opts) do
    items
    |> Enum.group_by(& &1.content_type)
    |> Enum.flat_map(fn {type, rows} -> records_for_type(type, rows, opts) end)
    |> Map.new()
  end

  defp records_for_type(type, rows, opts) do
    ids = rows |> Enum.map(& &1.content_id) |> Enum.uniq()
    # The whole row, not `[:id, :state]`: a `:publish` of a live record is
    # decided by its working copy (`classify_record/2`) — whether one is
    # pending, and whether the live page moved under it — and with those
    # selected out every live item read as "nothing to publish" on the
    # console even with changes saved (#1815).
    query = [filter: [id: [in: ids]]]

    found =
      type
      |> ContentTypes.list!(opts |> content_opts() |> Keyword.put(:query, query))
      |> Map.new(&{&1.id, &1})

    Enum.map(rows, &{&1.id, found[&1.content_id]})
  rescue
    # The content type was retired since the item was added.
    error ->
      Scoping.raise_unreadable(error)
      Enum.map(rows, &{&1.id, nil})
  end

  defp classify_resolved(_item, nil), do: {:error, "content no longer exists"}
  defp classify_resolved(item, record), do: classify_record(item, record)

  # --- go-live ---------------------------------------------------------------

  defp apply_all(release, items, actor, opts) do
    deadline = deadline()

    item_notes =
      Enum.reduce(items, [], fn item, acc ->
        check_deadline!(deadline, item)

        case apply_item(item, actor, opts) do
          {:ok, notes} -> notes ++ acc
          {:error, reason} -> Repo.rollback({item.id, reason})
        end
      end)

    refuse_unseen_items!(release, opts)

    {published, release_notes} =
      case CMS.mark_release_published(release, %{}, notifying(opts)) do
        {:ok, published, notes} -> {published, notes}
        {:error, reason} -> Repo.rollback({nil, describe(reason)})
      end

    # Inside the transaction on purpose: the delivery ledger rows and Oban jobs
    # this creates must vanish with everything else if a later step aborts, and
    # nothing after this point can abort. Automation is dispatched off the same
    # funnel (`Webhooks.dispatch/3`), so a rule scoped to `release` on
    # `published` fires here too; an "any content type" rule does not (#1995).
    Webhooks.dispatch("release.published", event_payload(published, items), published.org_id)

    {published, release_notes ++ item_notes}
  end

  # Every item this run read is `:applied` or `:skipped` by now, so a `:pending`
  # item left on the release is one the run never saw (#2740). Shipping past it
  # would strand it: `:pending` on a `:published` release, which `:cancel` and
  # `:set_action` refuse, holding its content's reservation against every
  # other release for good. `ReleaseOpenForEdit`'s row lock is what keeps such
  # an item out; this is the loud backstop if one gets in anyway. Not a silent
  # sweep to `:cancelled`, which would drop something an editor asked to ship:
  # the release fails as a whole, and a reopen-and-retry ships it.
  defp refuse_unseen_items!(release, opts) do
    case pending_items(release, opts) do
      [] ->
        :ok

      [first | _] = unseen ->
        Repo.rollback(
          {first.id,
           "#{length(unseen)} item(s) were added after this go-live read its list; " <>
             "nothing was changed. Reopen the release and publish it again."}
        )
    end
  end

  defp apply_item(item, actor, opts) do
    with {:ok, record} <- fetch_record(item, opts),
         :ok <- known_state(record) do
      prior = %{state: record.state, version: Map.get(record, :published_version_id)}

      case classify_record(item, record) do
        :apply -> transition(item, record, prior, actor, opts)
        {:skip, _why} -> mark_skipped(item, prior, opts)
        {:error, _reason} = error -> error
      end
    end
  end

  # A record in a state a newer release wrote (#3508) blocks the release, as
  # an unpublishable item does: it is neither "already down" nor publishable,
  # and its state can't be recorded as the item's `prior_state`.
  defp known_state(%{state: state}) do
    if state in KilnCMS.CMS.Content.states(),
      do: :ok,
      else: {:error, "is in a state this release of Kiln does not know (#{state})"}
  end

  defp transition(item, record, prior, actor, opts) do
    with {:ok, notes} <-
           run_transition(item.content_type, verb(item.action, record), record, actor, opts),
         {:ok, mark_notes} <- mark_applied(item, prior, opts) do
      {:ok, notes ++ mark_notes}
    end
  end

  defp mark_applied(item, prior, opts) do
    params = %{prior_state: prior.state, prior_version_id: prior.version}
    notified(CMS.mark_release_item_applied(item, params, notifying(opts)))
  end

  defp mark_skipped(item, prior, opts) do
    notified(CMS.mark_release_item_skipped(item, %{prior_state: prior.state}, notifying(opts)))
  end

  defp fail(release, items, reason, opts) do
    {item_id, message} = describe_failure(reason, items)

    marked =
      CMS.mark_release_failed(release, %{failure_reason: message, failed_item_id: item_id}, opts)

    outcome = abort_outcome(marked, release, "go-live", message, reason)
    announce_failure(marked, release, items, "publish")

    outcome
  end

  # The abort's log level and return value are decided by the outcome write, so
  # this runs AFTER it (#3075). A stale write means the release already left
  # its claim state while the run worked: an admin's `:abandon` won, which is an
  # outcome they asked for, not a failure. `announce_failure` says so at info;
  # here it only becomes `{:error, :abandoned}` so the worker does not log an
  # error for it either. Every other abort keeps its error line.
  defp abort_outcome({:error, marked_error}, release, what, message, reason) do
    if stale?(marked_error) do
      {:error, :abandoned}
    else
      Logger.error("Release #{release.id} #{what} aborted: #{message}")
      {:error, reason}
    end
  end

  defp abort_outcome(_marked, release, what, message, reason) do
    Logger.error("Release #{release.id} #{what} aborted: #{message}")
    {:error, reason}
  end

  # OUTSIDE the go-live transaction, necessarily: that transaction has already
  # rolled back, so a dispatch inside it would have vanished with the release it
  # was reporting on. This one commits on its own, like any other write here.
  #
  # A release that aborts unattended used to be silent — a `Logger.error` line
  # and a PubSub hop that only reaches a console page someone still has open.
  # An overnight launch could fail at 03:00 and the first anyone knew was
  # noticing the campaign wasn't live. `release.failed` puts the abort on the
  # same webhook/automation funnel as `release.published`, so an operator can
  # route it wherever they already route alerts.
  defp announce_failure({:ok, failed}, _release, items, mode),
    do: dispatch_failure(failed, items, mode)

  # The state write itself failed, so there is no `:failed` row to report.
  #
  # Usually the release is still in its claim state and only `:abandon` gets
  # it out — which is precisely the case worth being loud about, so report on
  # the release as we last knew it rather than staying silent.
  #
  # Except a `StaleRecord`: the outcome writes are compare-and-swaps from the
  # claim state (#2745), so a miss means the release already LEFT it while the
  # worker ran. `:abandon` is the only way out, and it recorded what is true.
  # Nothing is stuck, so that is said at info. The failure is still reported
  # once, on the release as this run knew it.
  defp announce_failure({:error, reason}, release, items, mode) do
    if stale?(reason) do
      Logger.info(
        "Release #{release.id}: the #{mode} failure was not recorded; " <>
          "the release was abandoned while the worker ran"
      )
    else
      Logger.error(
        "Release #{release.id}: could not record the #{mode} failure: #{describe(reason)}"
      )
    end

    dispatch_failure(release, items, mode)
  end

  defp dispatch_failure(release, items, mode) do
    payload =
      release
      |> event_payload(items)
      |> Map.merge(%{
        "mode" => mode,
        "failure_reason" => release.failure_reason,
        "failed_item_id" => release.failed_item_id
      })

    Webhooks.dispatch("release.failed", payload, release.org_id)
  end

  # --- rollback --------------------------------------------------------------

  defp undo_all(release, items, actor, opts) do
    deadline = deadline()

    item_notes =
      Enum.reduce(items, [], fn item, acc ->
        check_deadline!(deadline, item)

        case undo_item(item, actor, opts) do
          {:ok, notes} -> notes ++ acc
          {:error, reason} -> Repo.rollback({item.id, reason})
        end
      end)

    {rolled_back, release_notes} =
      case CMS.mark_release_rolled_back(release, %{}, notifying(opts)) do
        {:ok, rolled_back, notes} -> {rolled_back, notes}
        {:error, reason} -> Repo.rollback({nil, describe(reason)})
      end

    Webhooks.dispatch(
      "release.rolled_back",
      event_payload(rolled_back, items),
      rolled_back.org_id
    )

    {rolled_back, release_notes ++ item_notes}
  end

  # Rollback is driven by the item's captured PRIOR STATE, not by inverting its
  # action — that way one clause covers both a publish being undone and an
  # unpublish being undone, and the "put it back exactly as it was" contract is
  # written once.
  defp undo_item(item, actor, opts) do
    with {:ok, notes} <- undo_content(item, actor, opts),
         {:ok, mark_notes} <-
           notified(CMS.mark_release_item_rolled_back(item, %{}, notifying(opts))) do
      {:ok, notes ++ mark_notes}
    end
  end

  # Content that is gone has nothing to restore, so rollback records the item as
  # undone and moves on. Failing here instead would wedge the group permanently:
  # the release returns to `:published`, the item stays `:applied`, and every
  # retry hits the same deleted record — so one purged page would strand every
  # OTHER item of the release live, with no way to take the group down. Go-live
  # has the same shape of escape for an item whose desired state already holds.
  #
  # Only content that is known to be gone. A read that failed says nothing about
  # the record, and neither does a content type this release does not have when
  # the prior state is one it does not know either (#4083): a newer release that
  # added both left a record that may well be live, so that is refused. With a
  # known prior state, a type that no longer resolves is one that was removed.
  defp undo_content(item, actor, opts) do
    case lookup_record(item, opts) do
      {:ok, record} -> restore_state(item, record, actor, opts)
      {:error, :gone} -> record_as_undone(item)
      {:error, :unknown_type} -> undo_unresolved(item)
      {:error, :unreadable} -> {:error, "could not be read, so it can't be put back"}
    end
  end

  defp undo_unresolved(%{prior_state: prior} = item) do
    if known_prior_state?(prior), do: record_as_undone(item), else: unknown_prior_state(prior)
  end

  defp record_as_undone(item) do
    Logger.warning(
      "Release item #{item.id} (#{item.content_type} #{item.content_id}) has no content " <>
        "to roll back; recording it as undone"
    )

    {:ok, []}
  end

  defp known_prior_state?(prior), do: is_nil(prior) or prior in KilnCMS.CMS.Content.states()

  # It was live before the release: put it back up, carrying the exact body that
  # was live. The restore matters for an item the release UNPUBLISHED — content
  # can be edited freely while it is dark, and republishing the drifted body
  # would be a different page than the one rollback promised to bring back.
  defp restore_state(%{prior_state: :published} = item, record, actor, opts) do
    with {:ok, restore_notes} <- maybe_restore_version(item, record, actor, opts),
         {:ok, reloaded} <- fetch_record(item, opts),
         {:ok, notes} <- republish(item, reloaded, actor, opts) do
      {:ok, restore_notes ++ notes}
    end
  end

  # It was NOT live before the release, so the release is what put it up: take it
  # back down, and return it to `:in_review` if that is where it was — an
  # unpublish always lands in `:draft`, which would quietly lose a review that
  # was in flight.
  defp restore_state(%{prior_state: prior} = item, record, actor, opts)
       when prior in [:draft, :in_review, :archived, nil] do
    with {:ok, down_notes} <- take_down(item, record, actor, opts),
         {:ok, reloaded} <- fetch_record(item, opts),
         {:ok, notes} <- restore_review(item, reloaded, actor, opts) do
      {:ok, down_notes ++ notes}
    end
  end

  # A prior state a newer release recorded (#4083): not known to have been live
  # or down, so there is nothing to put the record back to. Refused rather than
  # guessed, which rolls back the whole group's rollback.
  defp restore_state(%{prior_state: prior}, _record, _actor, _opts),
    do: unknown_prior_state(prior)

  defp unknown_prior_state(prior) do
    {:error,
     "was in a state this version of Kiln does not know (#{prior}) before it was released, " <>
       "so it can't be put back. Update Kiln and roll back again, or change its documents by hand"}
  end

  defp republish(_item, %{state: :published}, _actor, _opts), do: {:ok, []}

  defp republish(item, record, actor, opts),
    do: run_transition(item.content_type, "publish", record, actor, opts)

  defp restore_review(%{prior_state: :in_review} = item, %{state: :draft} = record, actor, opts),
    do: run_transition(item.content_type, "submit", record, actor, opts)

  defp restore_review(_item, _record, _actor, _opts), do: {:ok, []}

  defp take_down(item, %{state: :published} = record, actor, opts),
    do: run_transition(item.content_type, "unpublish", record, actor, opts)

  defp take_down(_item, %{state: state}, _actor, _opts)
       when state in [:draft, :in_review, :archived],
       do: {:ok, []}

  # A state a newer release wrote (#3508): not known to be down, so not
  # recorded as undone.
  defp take_down(_item, %{state: state}, _actor, _opts),
    do: {:error, "is in a state this release of Kiln does not know (#{state})"}

  defp maybe_restore_version(%{prior_version_id: nil}, _record, _actor, _opts), do: {:ok, []}

  defp maybe_restore_version(%{prior_version_id: version_id} = item, record, actor, opts) do
    if drifted?(item, record) do
      restored =
        ContentTypes.restore_version(item.content_type, record, version_id, acting(opts, actor))

      note_left_out(restored, item)
      notified(restored)
    else
      {:ok, []}
    end
  end

  # A value its field no longer takes is left out rather than keeping the whole
  # release up (#3995). Nobody is watching a rollback, so it is logged: the
  # names, never the values, and only once the rollback has committed.
  defp note_left_out(restored, item) when elem(restored, 0) == :ok do
    case RestoreVersion.left_out(elem(restored, 1)) do
      [] ->
        :ok

      left_out ->
        AfterCommit.run(fn ->
          Logger.warning(
            "Release item #{item.id}: rolling back #{item.content_type} #{item.content_id} " <>
              "left out #{Enum.map_join(left_out, ", ", &"#{&1.field} (#{&1.reason})")}"
          )
        end)
    end
  end

  defp note_left_out(_refused, _item), do: :ok

  # Only reconstruct the prior body when the record actually changed after the
  # release touched it. Republishing an untouched record already yields exactly
  # the body that was live, and a needless restore is not free: it cuts another
  # version, re-fires the artifacts, and — for content whose history predates
  # version tracking — can legitimately fail to reconstruct required fields,
  # which would abort a rollback that had nothing to reconstruct in the first
  # place. A missing `applied_at` (an item written before this field existed)
  # reads as drifted, i.e. restore rather than assume.
  defp drifted?(%{applied_at: nil}, _record), do: true

  # A `:publish` applied to a record that was ALREADY live published its
  # working copy (docs/working-copy.md): the release moved the text, not the
  # state, so "republish as it stands" would leave the release's words up and
  # the prior body can only come back from its version.
  defp drifted?(%{action: :publish, prior_state: :published}, _record), do: true

  defp drifted?(%{applied_at: applied_at}, %{updated_at: updated_at}),
    do: DateTime.compare(updated_at, applied_at) == :gt

  defp drifted?(_item, _record), do: true

  defp run_transition(content_type, verb, record, actor, opts),
    do: notified(ContentTypes.transition(content_type, verb, record, acting(opts, actor)))

  # --- classification --------------------------------------------------------

  @doc """
  What one item would do right now: apply, skip (already true), or fail.
  """
  @spec classify(struct(), keyword()) :: classification()
  def classify(item, opts) do
    case fetch_record(item, opts) do
      {:ok, record} -> classify_record(item, record)
      {:error, reason} -> {:error, reason}
    end
  end

  # Publishing something already live, or taking down something already down, is
  # a no-op — the release's desired end state holds either way. Unless the live
  # record carries a working copy (docs/working-copy.md): then "publish" means
  # publish the changes, and the release is how those go live on the day.
  #
  # A live record whose page changed after its draft was saved (an API edit to
  # a field the draft also changed — `WorkingCopy.reconcile/1`) is an error,
  # not a skip and not an apply: publishing would overwrite the newer live
  # value with nobody to ask, and skipping would ship the release without the
  # draft the editor queued. So the item blocks the release, exactly as an
  # unpublishable item does — the console counts it and withholds go-live,
  # and a scheduled go-live fails as a whole, changing nothing — until someone
  # resolves it in the editor.
  defp classify_record(%{action: :publish}, %{state: :published} = record) do
    cond do
      not WorkingCopy.pending?(record) -> {:skip, :already_in_state}
      WorkingCopy.reconcile(record).conflicts != [] -> {:error, live_changed()}
      true -> :apply
    end
  end

  defp classify_record(%{action: :unpublish}, %{state: state})
       when state in [:draft, :in_review, :archived],
       do: {:skip, :already_in_state}

  defp classify_record(%{action: :publish}, %{state: state})
       when state not in [:draft, :in_review] do
    {:error, "cannot be published from #{state}"}
  end

  defp classify_record(_item, _record), do: :apply

  @doc """
  The reason a `:publish` item is blocked when its live page changed after the
  draft was saved — a constant, so the console can say it in the reader's
  language.
  """
  @spec live_changed() :: String.t()
  def live_changed, do: "live page changed since the draft — review before releasing"

  @doc """
  Whether a release write was refused because the release (or item) is no
  longer in the state the caller read (#2745).

  Two shapes say so. A `StaleRecord`: the struct still passed the state
  machine, but the row had moved and the transition's compare-and-swap filter
  matched nothing. A `NoMatchingTransition`: the caller's struct was already
  re-read into a state the transition doesn't leave from. Either way somebody
  else moved the release, and the answer is to re-read it, not to retry.
  """
  @spec stale?(term()) :: boolean()
  def stale?(%Ash.Error.Invalid{errors: errors}), do: Enum.any?(errors, &stale_error?/1)
  def stale?(_error), do: false

  defp stale_error?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp stale_error?(%AshStateMachine.Errors.NoMatchingTransition{}), do: true
  defp stale_error?(_error), do: false

  # --- shared helpers --------------------------------------------------------

  # FAIL CLOSED (#1659): `authorize_with: :error`, because a refused item read
  # under a filter policy is an EMPTY list, and an empty list is a release with
  # nothing in it — go-live would mark it `:published` having published
  # nothing, and rollback would mark it `:rolled_back` having restored nothing.
  # A refusal raises instead; the worker turns that into `:abandon`.
  defp pending_items(release, opts),
    do: CMS.list_release_items_with_status!(release.id, :pending, item_read_opts(opts))

  defp applied_items(release, opts),
    do: CMS.list_release_items_with_status!(release.id, :applied, item_read_opts(opts))

  defp item_read_opts(opts), do: Keyword.put(opts, :authorize_with, :error)

  # `get_record/3` returns an error for a content type that no longer exists (a
  # dynamic type deleted after the item was added) and for a record that was
  # trashed or purged. Both are real reasons a release can't ship, and
  # both must read as an error rather than as an exception escaping a transaction.
  defp fetch_record(item, opts) do
    case lookup_record(item, opts) do
      {:ok, record} -> {:ok, record}
      {:error, :gone} -> {:error, "content no longer exists"}
      {:error, :unknown_type} -> {:error, "unknown content type #{item.content_type}"}
      {:error, :unreadable} -> {:error, "could not be read"}
    end
  end

  # `fetch_record/2` with the three reasons apart, for rollback, which may
  # record an item as undone for only some of them.
  defp lookup_record(item, opts) do
    case ContentTypes.get_record(item.content_type, item.content_id, content_opts(opts)) do
      {:ok, record} -> {:ok, record}
      {:error, :unknown_content_type} -> {:error, :unknown_type}
      {:error, error} -> {:error, if(not_found?(error), do: :gone, else: :unreadable)}
    end
  rescue
    error ->
      Logger.error("Release item #{item.id} could not be read: #{Exception.message(error)}")
      {:error, :unreadable}
  end

  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: [_ | _] = errors}), do: Enum.all?(errors, &not_found?/1)
  defp not_found?(_error), do: false

  # On a record that is already live the only thing left to publish is its
  # working copy (`classify_record/2` lets exactly that case through). Rollback
  # needs nothing new: `prior_version_id` is the pre-release
  # `published_version_id`, and `maybe_restore_version/4` restores it and finds
  # the record still published.
  defp verb(:publish, %{state: :published}), do: "publish_changes"
  defp verb(:publish, _record), do: "publish"
  defp verb(:unpublish, _record), do: "unpublish"

  # Ash DROPS a resource's notifications (PubSub, GraphQL subscriptions, the
  # console's live updates) when the action runs inside a transaction it did not
  # open — it can't publish an event for a write that might still roll back. Every
  # write here is in exactly that position, so each one asks for its notifications
  # back and the caller replays them with `Ash.Notifier.notify/1` after the commit.
  # Without this the site would go live and nothing subscribed would hear about it.
  defp notifying(opts), do: Keyword.put(opts, :return_notifications?, true)

  defp acting(opts, actor),
    do: opts |> content_opts() |> notifying() |> Keyword.put(:actor, actor) |> held()

  # The content actions' `after_transaction` hooks run inside the release's
  # transaction, as each action returns — before anything commits. Every one is
  # either a write that belongs inside it (the fire and webhook Oban jobs, the
  # `published_version_id` pointer, the artifact rows an unpublish destroys:
  # they go live or vanish with the release) or an effect held by
  # `KilnCMS.AfterCommit` until `run_transaction/1` commits (the calendar,
  # collab and task broadcasts, GraphQL retractions, workflow notifications,
  # audit anchors, cache evictions). That audit is what lets these actions
  # silence Ash's nested-hook warning; a new hook on `:publish`, `:unpublish`,
  # `:publish_changes`, `:restore_version` or `:submit_for_review` that is
  # neither has to be added to one list or the other.
  defp held(opts),
    do:
      Keyword.update(opts, :context, AfterCommit.context(), &Map.merge(&1, AfterCommit.context()))

  defp notified({:ok, _record, notifications}), do: {:ok, notifications}
  defp notified({:ok, _record}), do: {:ok, []}
  defp notified({:error, reason}), do: {:error, describe(reason)}

  # The release's own bookkeeping — reading its items, the `mark_*` writes on
  # the release and its items — runs as the system actor (#1659), which
  # `ContentRelease` and `ReleaseItem` admit for exactly those actions (see
  # `docs/policy-matrix.md`, "The system actor"). The authorization decision was
  # made when an admin claimed the release (`:start` / `:start_rollback` are
  # admin-only); no person may call a `mark_*` write.
  defp system_opts(release),
    do: [actor: KilnCMS.CMS.Housekeeping.system(:releases), tenant: release.org_id]

  # The CONTENT steps of a claimed release: reading each record and running
  # its publish / unpublish / restore. `triggering_actor/1` rides along as the
  # actor for attribution only.
  defp content_opts(opts) do
    case Keyword.get(opts, :actor) do
      # authorize?: false — the worker publishes types the claiming admin may
      # not hold individually, which is the point of an admin approving a
      # release as a whole; and the system actor holds no content read or write
      # by design (#1402), so there is no narrower actor to run these as. Only
      # the system options reach this clause: a console caller's own actor
      # keeps its reads authorized (`readiness_opts/2`).
      %KilnCMS.SystemActor{} -> Keyword.put(opts, :authorize?, false)
      _caller -> opts
    end
  end

  # Resolve "does publishing complete open tasks" ONCE for the whole release
  # (#818), here rather than in `Changes.AutoCompleteTasks`, for the same reason
  # `resolve_records/2` reads readiness once per content type rather than once
  # per item: a 500-item release would otherwise issue 500 identical settings
  # lookups for one org.
  #
  # Before `run_transaction/1` on purpose. Inside it, a failed read would abort
  # the whole release rather than degrading — see `Changes.AutoCompleteTasks`.
  defp with_task_settings(opts, release) do
    Keyword.put(opts, :context, %{
      auto_complete_default: KilnCMS.CMS.TaskSettings.site_default(release.org_id)
    })
  end

  defp triggering_actor(%{triggered_by_id: nil}), do: nil

  # Users are global, not org-partitioned — no tenant here.
  defp triggering_actor(%{triggered_by_id: id}) do
    # authorize?: false — `User` reads are self-only, and the id is the admin
    # who claimed the release. The user is attribution on the version history
    # and audit chain; it authorizes nothing (see `content_opts/1`). A system
    # read grant on `User` would cover every account on the deployment (#1402).
    case KilnCMS.Accounts.get_user(id, authorize?: false) do
      {:ok, user} -> user
      _ -> nil
    end
  end

  # Checked BETWEEN items, which is the only safe place to stop: an item is a
  # publish plus its version, audit and webhook writes, and cutting it in half
  # would leave the very inconsistency the transaction exists to prevent. So the
  # budget is a bound on how long the release may keep *starting* work, and the
  # worst case is one item's overrun beyond it.
  #
  # `Repo.rollback/1` in the same `{item_id, message}` shape every other abort
  # uses, so a release that runs out of budget lands in `:failed` naming the item
  # it stopped at — an operator can raise `max_items`, raise the budget, or split
  # the release, and the reason on the console says which.
  defp check_deadline!(deadline, item) do
    left = deadline_left(deadline)

    if left <= 0 do
      Repo.rollback(
        {item.id,
         "release exceeded its #{transaction_timeout_ms()}ms budget before this item; " <>
           "nothing was changed. Split the release or raise :transaction_timeout_ms."}
      )
    end
  end

  # Room for the COMMIT (or ROLLBACK) *after* the budget is spent. The `:timeout`
  # below reaches BEGIN/COMMIT/ROLLBACK and nothing else — see
  # `transaction_timeout_ms/0` — so handing it the budget itself would bound the
  # commit by an allowance the release has by definition just exhausted, and a
  # release that used its full budget would fail while flushing work that had
  # already succeeded. The budget governs when we stop *starting* items;
  # finishing what was started gets its own room.
  @commit_grace_ms :timer.seconds(30)

  # `check_deadline!/2` is the bound that actually holds; this one only keeps a
  # wedged connection from hanging the worker forever.
  #
  # `AfterCommit.deferring/1` holds what the items' hooks must not do before the
  # commit (see `held/1`), runs it once the whole release has committed, and
  # drops it when any item rolls the release back.
  defp run_transaction(fun) do
    AfterCommit.deferring(fn ->
      Repo.transaction(fun, timeout: transaction_timeout_ms() + @commit_grace_ms)
    end)
  end

  defp event_payload(release, items) do
    %{
      "id" => release.id,
      "name" => release.name,
      "state" => to_string(release.state),
      "published_at" => release.published_at && DateTime.to_iso8601(release.published_at),
      "items" =>
        Enum.map(items, fn item ->
          %{
            "type" => item.content_type,
            "id" => item.content_id,
            "action" => to_string(item.action)
          }
        end)
    }
  end

  # Two shapes reach us. Our own `Repo.rollback({item_id, message})` carries the
  # item outright. But an Ash action that fails INSIDE an existing transaction
  # rolls the transaction back itself (`Ash.Actions.Helpers.rollback_if_in_transaction`),
  # so the term is Ash's changeset for the content record that failed — from
  # which the item is recoverable by id. Anything else degrades to "no item".
  defp describe_failure({item_id, message}, _items) when is_binary(message),
    do: {item_id, message}

  defp describe_failure(%Ash.Changeset{data: %{id: content_id}} = changeset, items) do
    item = Enum.find(items, &(&1.content_id == content_id))
    {item && item.id, describe(changeset)}
  end

  defp describe_failure(other, _items), do: {nil, describe(other)}

  # Ash error breakdowns are multi-line and can be long; `failure_reason` is a
  # console field, not a log.
  @reason_limit 500

  defp describe(%Ash.Changeset{errors: errors}) when errors != [],
    do: errors |> Ash.Error.to_error_class() |> describe()

  defp describe(reason) when is_binary(reason), do: String.slice(reason, 0, @reason_limit)

  defp describe(reason) when is_exception(reason),
    do: reason |> Exception.message() |> String.slice(0, @reason_limit)

  defp describe(reason), do: reason |> inspect() |> String.slice(0, @reason_limit)
end
