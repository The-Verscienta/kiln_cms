defmodule KilnCMS.Readback do
  @moduledoc """
  **Read-back checks** (#3951): after a consumer's endpoint acknowledged a
  publish, a live edit or a withdrawal, look at the page it serves and record
  whether the change is there.

  A 2xx says a webhook was received. It says nothing about the page: a receiver
  can answer 200 and keep serving what it had. `KilnCMS.Propagation` measures
  the first; this answers the second, and only where an admin approved it
  (`KilnCMS.CMS.ReadbackTarget`).

  ## The course of a check

    1. `open/5`, from the webhook fan-out: one `KilnCMS.CMS.ReadbackCheck` per
       endpoint that was sent the event and has an active target, and every
       unsettled check of the document it overtakes marked superseded.
    2. `acknowledged/2`, from the delivery worker at the 2xx, queues the first
       look; `not_delivered/1` ends the check when the delivery was given up.
    3. `KilnCMS.Readback.CheckWorker` looks, `KilnCMS.Readback.Judge` judges.
    4. `KilnCMS.Readback.SweepWorker` picks up a check that lost its place in
       this: nobody told it about its delivery, or its job is gone.

  Which transitions open one: `published`, and `restored` of a live document
  (`:publish`); `updated` (`:update`); `unpublished`, and `deleted` of a live
  document (`:withdraw`). A re-fire does not: it leaves `updated_at` where it
  was, so no page could show that it landed. Nor does a document an anonymous
  reader may not see (members only, or behind a passphrase), since the looks
  are anonymous.

  ## Which transition is the current one

  The document's row decides, read again here and before every look, as an
  anonymous reader would see it. Not the order events arrive in, and not their
  timestamps: those only tell two edits of a still-live document apart.

  Two openings of one document can run at the same moment on two processes,
  each reading before the other has written. So each reads the document's checks
  again after writing its own and ends the ones that are not the current
  question (`end_overtaken/3`); whichever writes last sees both.

  ## What is reported

  `for_document/3` is one document's checks, for the governance trail, and
  `summary/2` a site's over a window. Whether a check is still going is
  `settled_at`'s to say, never the state's: `outcome/1`. Each check that settles
  emits `telemetry_event/0`.

  ## Never in the way

  Opening runs after the commit (`KilnCMS.AfterCommit`), and nothing here
  raises into a publish or a delivery: a failure is logged and costs the
  check. Inside a transaction nobody deferred for, where one failed statement
  would take the caller's work down with it, opening is handed to a job
  (`KilnCMS.Readback.OpenWorker`) that commits or rolls back with it.
  """
  require Ash.Query
  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ReadbackCheck
  alias KilnCMS.CMS.WebhookEndpoint
  alias KilnCMS.Propagation
  alias KilnCMS.Readback.Judge
  alias KilnCMS.Readback.OpenWorker
  alias KilnCMS.Readback.StillShownNotice
  alias KilnCMS.Readback.Template
  alias KilnCMS.Webhooks

  @typedoc """
  A document's transition, as `transition/3` reads it off the action. `slug`
  and `locale` are the ones the document was live under: an unpublish folds a
  held rename into the row, and that address was never served. `public?` is nil
  when the caller's record was loaded without the fields that say.

  The action's record is merged over the copy its caller held, which may predate
  a rename, so `open_now/1` takes these three from the row instead. Only where
  the withdrawal itself wrote over them (`folded?`) can it not, and there they
  come from the copy `KilnCMS.CMS.Changes.FoldWorkingCopy` brought up to the
  row first.
  """
  @type transition :: %{
          kind: :publish | :update | :withdraw,
          document_id: Ecto.UUID.t(),
          revision: DateTime.t(),
          slug: String.t() | nil,
          locale: String.t() | nil,
          public?: boolean() | nil,
          folded?: boolean()
        }

  # What says where a document is served, and for whom.
  @served [:slug, :locale, :audience, :access_password_hash]

  # The first look waits for the consumer to have done something with the
  # webhook it just acknowledged.
  @first_look_seconds 5
  # Between the looks of one batch, so a release is not a burst; at most ten
  # minutes, so it does not eat the two hours the looks are spread over.
  @spread_seconds 2
  @max_spread 300

  # See `too_old?/1`. Over the looks' two hours, the six a busy node may add and
  # the three before `Oban.Lifeline` gives back a dead node's job.
  @max_age_hours 24

  @event [:kiln_cms, :readback, :settled]

  # ── Opening ────────────────────────────────────────────────────────────────

  @doc """
  What `changeset`'s action, which returned `record` and is announced as
  `verb`, did to the document, or nil when it is nothing a page could show.
  """
  @spec transition(Ash.Changeset.t(), struct(), String.t()) :: transition() | nil
  def transition(changeset, record, verb) do
    live? = record.state == :published

    with kind when not is_nil(kind) <- kind(verb, live?, changeset.data.state == :published),
         %DateTime{} = revision <- record.updated_at do
      source = if kind == :withdraw, do: changeset.data, else: record

      %{
        kind: kind,
        document_id: record.id,
        revision: revision,
        folded?: Enum.any?(@served, &Ash.Changeset.changing_attribute?(changeset, &1))
      }
      |> Map.merge(served(source))
    else
      _nothing_to_check -> nil
    end
  end

  defp kind("published", true, _was_live?), do: :publish
  defp kind("restored", true, _was_live?), do: :publish
  defp kind("updated", true, _was_live?), do: :update
  defp kind("unpublished", _live?, _was_live?), do: :withdraw
  defp kind("deleted", _live?, true), do: :withdraw
  defp kind(_verb, _live?, _was_live?), do: nil

  # `Map.get/2`: this runs ahead of the webhook, so nothing here may raise.
  defp served(record) do
    %{
      slug: string(Map.get(record, :slug)),
      locale: string(Map.get(record, :locale)),
      public?: public?(Map.get(record, :audience), Map.get(record, :access_password_hash))
    }
  end

  defp string(value) when is_binary(value), do: value
  defp string(_not_loaded), do: nil

  defp public?(audience, hash) when is_atom(audience) and not is_nil(audience),
    do: audience == :public and unlocked?(hash)

  # An audience this release doesn't know (#3508) is not public: no anonymous
  # read returns the record.
  defp public?(%KilnCMS.Types.UnknownAtom{}, _hash), do: false
  defp public?(_not_loaded, _hash), do: nil

  defp unlocked?(nil), do: true
  defp unlocked?(hash) when is_binary(hash), do: false
  defp unlocked?(_not_loaded), do: nil

  @doc """
  Open the checks of `transition`, dispatched as `event`, for the webhook
  `deliveries` it was sent as. Called by the fan-out for every document event,
  one that went to no endpoint included: it may still overtake an older check.

  Always `:ok`, and it never raises. After the commit when there is one to wait
  for.
  """
  @spec open(String.t(), transition() | nil, Ash.ToTenant.t(), [struct()], String.t() | nil) ::
          :ok
  def open(_event, nil, _org, _deliveries, _propagation_id), do: :ok

  def open(event, transition, org, deliveries, propagation_id) do
    opening = %{
      event: event,
      transition: transition,
      org_id: KilnCMS.Accounts.org_id(org),
      delivery_ids: Enum.map(deliveries, & &1.id),
      propagation_id: propagation_id,
      transitioned_at: DateTime.utc_now()
    }

    KilnCMS.AfterCommit.run(fn ->
      guarded("#{event} of #{transition.document_id} opened no check", fn ->
        open_or_enqueue(opening)
      end)
    end)
  end

  # Nothing of read-back's own is touched inside somebody else's transaction: a
  # statement that fails there aborts all of it, and no rescue can undo that.
  #
  # Not even to ask whether the site has a target, so a site without one gets
  # the job too, which finds that out and stops. The job's insert is the one
  # statement here, of the kind the fan-out beside it just made for each
  # delivery; a read of another table would be a new way to fail the caller.
  defp open_or_enqueue(opening) do
    if KilnCMS.Repo.in_transaction?(),
      do: OpenWorker.enqueue(opening),
      else: open_now(opening)
  end

  @doc false
  # The work of `open/5`, for it and for `OpenWorker`. Raises on a failure.
  # Safe to run again for the same opening.
  @spec open_now(map()) :: :ok
  def open_now(%{transition: transition, org_id: org_id} = opening) do
    {type, _verb} = WebhookEndpoint.event_parts(opening.event)

    if targets?(type, org_id) do
      earlier = checks_of(transition.document_id, org_id, opening.delivery_ids)
      row = live_row(type, transition.document_id, org_id)
      transition = locate(transition, row, type, org_id)
      opening = %{opening | transition: transition}
      place = place(transition, row, earlier)
      supersede_earlier(place, earlier)

      for delivery <- deliveries(opening, org_id),
          target = target_for(delivery, type, org_id),
          opens?(place, transition) do
        open_check(opening, type, delivery, target, place, earlier)
      end

      if place == :current do
        end_overtaken(type, transition.document_id, org_id)
        # Last, since no check depends on it.
        resolve_notices(opening, earlier, org_id)
      end
    end

    :ok
  end

  # The admins may have been told that an earlier withdrawal's page still showed
  # the document (#3980). Whether it does is the new checks' question now. Read
  # back, not taken from the loop: a second run of this opening finds them all
  # written already, by a first that may not have come this far.
  defp resolve_notices(%{delivery_ids: ids}, earlier, org_id) do
    if Enum.any?(earlier, &(&1.kind == :withdraw)) do
      CMS.list_readback_checks!(
        [query: Ash.Query.filter(ReadbackCheck, delivery_id in ^ids and state != :superseded)] ++
          read_opts(org_id)
      )
      |> Enum.each(&StillShownNotice.resolve/1)
    end
  end

  defp locate(%{kind: :withdraw, folded?: false} = transition, nil, type, org_id) do
    case withdrawn_row(type, transition.document_id, org_id) do
      nil -> %{transition | slug: nil}
      row -> Map.merge(transition, served(row))
    end
  end

  defp locate(%{kind: :withdraw} = transition, _row, _type, _org_id), do: transition
  defp locate(transition, nil, _type, _org_id), do: transition
  defp locate(transition, row, _type, _org_id), do: Map.merge(transition, served(row))

  # `:current`, or `:overtaken` by something that already happened to the
  # document, or `:hidden`: an anonymous reader may not see it.
  defp place(%{kind: :withdraw}, %{}, _earlier), do: :overtaken

  defp place(%{kind: :withdraw, public?: public?}, nil, _earlier),
    do: if(public? == false, do: :hidden, else: :current)

  defp place(%{public?: true}, nil, _earlier), do: :overtaken
  defp place(_live_kind, nil, _earlier), do: :hidden

  # Live, and this transition wrote the row as it stands: current, whatever
  # the clocks of earlier ones say. Otherwise the edit that did, or a later one,
  # may already have its check, and then this one is late. The first of the two
  # is asked of the row: by the clock alone, one that stepped back since would
  # make this the newer.
  defp place(%{revision: revision}, %{updated_at: revision}, _earlier), do: :current

  defp place(transition, row, earlier) do
    overtaken? =
      Enum.any?(earlier, fn check ->
        check.kind != :withdraw and
          (check.expected_revision == row.updated_at or
             DateTime.after?(check.expected_revision, transition.revision))
      end)

    if overtaken?, do: :overtaken, else: :current
  end

  defp opens?(:hidden, _transition), do: false
  defp opens?(_place, _transition), do: true

  defp supersede_earlier(:overtaken, _earlier), do: :ok

  defp supersede_earlier(place, earlier) do
    # A document gone from public view ends the checks that expected it there.
    # Not an open withdrawal: whether the old page is gone is still the question.
    for check <- earlier,
        is_nil(check.settled_at),
        place == :current or check.kind != :withdraw do
      supersede(check)
    end

    :ok
  end

  # The checks of the document as they are now, this opening's own included,
  # down to the one per target that asks the current question. Two that both
  # stayed open would answer out of turn: the older one's later 404 would be
  # ignored by `proven?/1`, which goes by the order of the transitions.
  #
  # The checks before the row, and never the other way round. Whatever happens
  # to the document in between is then in the row and not in the list, where it
  # costs nothing: its own opening comes back here. The reverse would hold a
  # check that is right against a row that no longer is, and end it, and nobody
  # would look at the page.
  defp end_overtaken(type, document_id, org_id) do
    checks = checks_of(document_id, org_id, [])
    row = live_row(type, document_id, org_id)

    {withdrawals, live} =
      checks
      |> Enum.reject(&(&1.state == :superseded))
      |> Enum.split_with(&(&1.kind == :withdraw))

    {asked, moot} = if row, do: {live, withdrawals}, else: {withdrawals, live}

    for check <- moot ++ overtaken(asked, row), is_nil(check.settled_at), do: supersede(check)

    :ok
  end

  # A withdrawal that settled earlier says nothing about this one: which of the
  # two is the newer is a clock's word, and that never ends a withdrawal's
  # check (`place/3`). Between two still open it may: they ask the same.
  defp overtaken(asked, row) do
    asked = Enum.reject(asked, &(&1.kind == :withdraw and &1.settled_at))
    newest = Enum.max_by(asked, &rank(&1, row), fn -> nil end)

    current =
      asked
      |> Enum.filter(&(&1.expected_revision == newest.expected_revision))
      |> Enum.group_by(& &1.target_id)
      |> MapSet.new(fn {_target_id, checks} -> Enum.max_by(checks, &rank(&1, row)).id end)

    Enum.reject(asked, &MapSet.member?(current, &1.id))
  end

  # The document's row decides when it can; then the revision, then the moment
  # of dispatch. The id only makes two processes choose alike.
  defp rank(check, row) do
    {not is_nil(row) and check.expected_revision == row.updated_at,
     DateTime.to_unix(check.expected_revision, :microsecond),
     DateTime.to_unix(check.transitioned_at, :microsecond),
     DateTime.to_unix(check.inserted_at, :microsecond), check.id}
  end

  defp open_check(opening, type, delivery, target, place, earlier) do
    %{transition: transition, org_id: org_id} = opening

    check =
      CMS.open_readback_check!(
        %{
          endpoint_id: target.endpoint_id,
          target_id: target.id,
          propagation_id: opening.propagation_id,
          delivery_id: delivery.id,
          document_type: type,
          document_id: transition.document_id,
          event: opening.event,
          kind: transition.kind,
          url: address(target, transition),
          url_template: target.url_template,
          expected_revision: transition.revision,
          comparable: comparable?(transition, earlier),
          withdrawal_condition: if(transition.kind == :withdraw, do: target.withdrawal_condition),
          transitioned_at: opening.transitioned_at,
          current: place == :current
        },
        opts(org_id)
      )

    report_settled(check)

    # The delivery may have finished before its check existed, and then nobody
    # else will say so. Read after the insert, so one of the two always sees
    # the other; both may, and the second is a no-op.
    case CMS.get_webhook_delivery!(delivery.id, read_opts(org_id)) do
      %{status: :succeeded, delivered_at: at} -> acknowledge(check, at || DateTime.utc_now())
      %{status: :failed} -> give_up(check)
      _pending -> :ok
    end
  end

  # For a withdrawal this is where the document was last live. Whether it was
  # ever verified there is asked at each look (`proven?/1`), and until then a
  # 404 proves nothing.
  #
  # No address when the record the caller held does not say whether the page
  # was public: a look could be answered 404 for being anonymous.
  defp address(_target, %{public?: nil, kind: :withdraw}), do: nil

  defp address(target, transition) do
    values = %{slug: transition.slug, locale: transition.locale, id: transition.document_id}

    # An address longer than Kiln takes anywhere is none either: cut short, it
    # would be another page's.
    with {:ok, url} <- Template.expand(target.url_template, values),
         true <- String.length(url) <= KilnCMS.Limits.url() do
      url
    else
      _none -> nil
    end
  end

  # Strictly newer than every revision recorded for the document, expected or
  # seen. Irrelevant to a withdrawal, which no revision can prove.
  #
  # One seen may be this transition's own, to the microsecond: the page was
  # read between the write and its dispatch. That check expected an older one,
  # or the first condition has refused already. Equal only to the millisecond
  # is not enough; that can be another write.
  defp comparable?(%{revision: revision}, earlier) do
    Enum.all?(earlier, fn %{expected_revision: expected, seen_revision: seen} ->
      Judge.newer?(revision, expected) and
        (is_nil(seen) or Judge.newer?(revision, seen) or
           DateTime.compare(revision, seen) == :eq)
    end)
  end

  # Any target of the type, inactive ones too: switching one off leaves its
  # open checks to be superseded.
  defp targets?(type, org_id) do
    CMS.list_readback_targets!(
      [
        query:
          CMS.ReadbackTarget
          |> Ash.Query.filter(document_type == ^type)
          |> Ash.Query.select([:id])
          |> Ash.Query.limit(1)
      ] ++ read_opts(org_id)
    ) != []
  end

  defp target_for(%{endpoint_id: nil}, _type, _org_id), do: nil

  defp target_for(%{endpoint_id: endpoint_id}, type, org_id) do
    CMS.list_readback_targets!(
      [
        query:
          Ash.Query.filter(
            CMS.ReadbackTarget,
            endpoint_id == ^endpoint_id and document_type == ^type and active == true
          )
      ] ++ read_opts(org_id)
    )
    |> List.first()
  end

  defp deliveries(%{delivery_ids: []}, _org_id), do: []

  # Without those a first run of this opening already wrote a check for.
  defp deliveries(%{delivery_ids: ids}, org_id) do
    opened =
      CMS.list_readback_checks!(
        [
          query:
            ReadbackCheck
            |> Ash.Query.filter(delivery_id in ^ids)
            |> Ash.Query.select([:delivery_id])
        ] ++ read_opts(org_id)
      )
      |> MapSet.new(& &1.delivery_id)

    CMS.list_webhook_deliveries!(
      [
        query:
          CMS.WebhookDelivery
          |> Ash.Query.filter(id in ^ids)
          |> Ash.Query.select([:id, :endpoint_id])
      ] ++ read_opts(org_id)
    )
    |> Enum.reject(&MapSet.member?(opened, &1.id))
  end

  # Every check of the document, at every target, but this opening's own.
  defp checks_of(document_id, org_id, delivery_ids) do
    CMS.list_readback_checks!(
      [
        query:
          ReadbackCheck
          |> Ash.Query.filter(
            document_id == ^document_id and
              (is_nil(delivery_id) or delivery_id not in ^delivery_ids)
          )
          |> Ash.Query.select([
            :id,
            :org_id,
            :target_id,
            :kind,
            :state,
            :expected_revision,
            :seen_revision,
            :transitioned_at,
            :settled_at,
            :inserted_at
          ])
      ] ++ read_opts(org_id)
    )
  end

  # ── The webhook's outcome ──────────────────────────────────────────────────

  @doc """
  The endpoint answered `delivery` with a 2xx at `at`: its check, if it has
  one, is acknowledged and its first look queued. Called by
  `KilnCMS.Webhooks.DeliveryWorker`. Always `:ok`.
  """
  @spec acknowledged(struct(), DateTime.t()) :: :ok
  def acknowledged(delivery, at), do: delivery_outcome(delivery, &acknowledge(&1, at))

  @doc "`delivery` was given up on: its check, if it has one, ends there."
  @spec not_delivered(struct()) :: :ok
  def not_delivered(delivery), do: delivery_outcome(delivery, &give_up/1)

  defp delivery_outcome(%{id: id, org_id: org_id}, fun) do
    guarded("delivery #{id}: its check was not told", fn ->
      CMS.list_readback_checks!(
        [query: Ash.Query.filter(ReadbackCheck, delivery_id == ^id and state == :waiting)] ++
          read_opts(org_id)
      )
      |> Enum.each(fun)
    end)
  end

  @doc false
  @spec acknowledge(struct(), DateTime.t()) :: :ok
  def acknowledge(check, at) do
    delay = @first_look_seconds + @spread_seconds * first_looks_waiting(check)
    next = DateTime.add(DateTime.utc_now(), jitter(delay), :millisecond)

    check
    |> CMS.acknowledge_readback_check(
      %{acknowledged_at: at, next_look_at: next},
      opts(check.org_id)
    )
    |> settled_or_raise()
  end

  @doc false
  @spec give_up(struct()) :: :ok
  def give_up(check) do
    check |> CMS.mark_readback_check_not_delivered(%{}, opts(check.org_id)) |> settled_or_raise()
  end

  @doc false
  @spec supersede(struct()) :: :ok
  def supersede(check) do
    check |> CMS.supersede_readback_check(%{}, opts(check.org_id)) |> settled_or_raise()
  end

  @doc false
  # `acknowledged_at`: the 2xx of a check nobody had told about it.
  @spec expire(struct(), DateTime.t() | nil) :: :ok
  def expire(check, acknowledged_at \\ nil) do
    input = if acknowledged_at, do: %{acknowledged_at: acknowledged_at}, else: %{}
    check |> CMS.expire_readback_check(input, opts(check.org_id)) |> settled_or_raise()
  end

  @doc """
  Whether a look would no longer say anything about a transition acknowledged
  `at`: a day after the 2xx, when the last of its looks was due after two
  hours. What it would find then may be something else's doing.
  """
  @spec too_old?(DateTime.t()) :: boolean()
  def too_old?(at), do: DateTime.before?(at, oldest_acknowledged())

  @doc false
  @spec oldest_acknowledged() :: DateTime.t()
  def oldest_acknowledged, do: DateTime.add(DateTime.utc_now(), -@max_age_hours, :hour)

  # How many of the target's checks are queued for their first look: a release
  # of 200 pages is acknowledged within seconds. Only looks still to come: one
  # whose time has passed is running now or was lost, and holds nobody up.
  defp first_looks_waiting(%{target_id: target_id, org_id: org_id}) do
    CMS.list_readback_checks!(
      [
        query:
          ReadbackCheck
          |> Ash.Query.filter(
            target_id == ^target_id and state == :acknowledged and is_nil(settled_at) and
              next_look_at > ^DateTime.utc_now()
          )
          |> Ash.Query.select([:id])
          |> Ash.Query.limit(@max_spread)
      ] ++ read_opts(org_id)
    )
    |> length()
  end

  @doc false
  # `seconds` in milliseconds, plus up to a tenth: checks that were queued
  # together do not stay in step.
  @spec jitter(non_neg_integer()) :: pos_integer()
  def jitter(seconds), do: seconds * 1_000 + :rand.uniform(max(seconds * 100, 1_000))

  # ── What the worker asks ───────────────────────────────────────────────────

  @doc """
  Whether `check` is still the question to ask, read off its target and its
  document as they are now: `{:current, revision}` (the document's own, nil for
  a withdrawn one) or `:moved_on`. Raises when either cannot be read, which
  must not pass for "gone".
  """
  @spec currency(struct()) :: {:current, DateTime.t() | nil} | :moved_on
  def currency(check) do
    if approved?(check),
      do:
        document_currency(check, live_row(check.document_type, check.document_id, check.org_id)),
      else: :moved_on
  end

  @doc """
  Whether `check`'s document is live again, as an anonymous reader would see it.
  Raises when that cannot be read.
  """
  @spec live?(struct()) :: boolean()
  def live?(check),
    do: not is_nil(live_row(check.document_type, check.document_id, check.org_id))

  defp document_currency(%{kind: :withdraw}, nil), do: {:current, nil}
  defp document_currency(%{kind: :withdraw}, _live), do: :moved_on
  defp document_currency(_check, nil), do: :moved_on
  defp document_currency(_check, row), do: {:current, row.updated_at}

  # The approval is for that address and no other, so a target that was
  # removed, switched off or re-pointed is asked nothing more.
  defp approved?(%{target_id: nil}), do: false

  defp approved?(check) do
    target =
      CMS.get_readback_target!(
        check.target_id,
        [not_found_error?: false] ++ read_opts(check.org_id)
      )

    match?(%{active: true}, target) and target.url_template == check.url_template
  end

  @doc """
  Whether a 404 at `check`'s address can mean its document was taken down: the
  last time anything was learned about the document at this target, it was the
  document itself, at this exact address, and it has not been live at another
  one since.

  Earlier withdrawals are evidence like any other check: a page that went away
  with one, and was not seen again after the republish, is not proven. Nor is a
  move excused for never having been looked at.

  The order is the one the transitions were dispatched in, by the clock of the
  node that dispatched each. Two nodes whose clocks are further apart than two
  changes of a document can put those two the wrong way round, here and in what
  the prune keeps; nothing recorded could tell. Nodes are expected to keep their
  clocks in step.

  The prune keeps what this reads (`KilnCMS.CMS.ReadbackCheck`); change the two
  together.
  """
  @spec proven?(struct()) :: boolean()
  def proven?(%{kind: :withdraw, url: url, target_id: target_id} = check)
      when is_binary(url) and is_binary(target_id) do
    %{id: id, document_id: document_id} = check

    others =
      CMS.list_readback_checks!(
        [
          query:
            ReadbackCheck
            |> Ash.Query.filter(
              target_id == ^target_id and document_id == ^document_id and id != ^id
            )
            |> Ash.Query.sort(transitioned_at: :desc, inserted_at: :desc)
            |> Ash.Query.select([:id, :url, :last_evidence])
        ] ++ read_opts(check.org_id)
      )

    case Enum.split_while(others, &is_nil(&1.last_evidence)) do
      {since, [%{last_evidence: :shown, url: ^url} | _]} -> Enum.all?(since, &(&1.url == url))
      _never_moved_or_contradicted -> false
    end
  end

  def proven?(_check), do: false

  # The document as an anonymous reader would get it, or nil: unpublished,
  # trashed, members only or locked. The pipeline's actor holds no grant on
  # content, so the read policy gives it what it gives a visitor, and that is
  # exactly the question. A read that fails raises.
  defp live_row(type, id, org_id) do
    case row(type, id, actor: Webhooks.system(), tenant: org_id) do
      %{state: :published, audience: :public} = row -> row
      _not_public -> nil
    end
  end

  defp row(type, id, opts) do
    opts =
      [not_found_error?: false, query: [select: [:id, :state, :updated_at | @served]]] ++ opts

    result =
      case CMS.ContentTypes.get(type, opts[:tenant]) do
        %{source: :compiled} = compiled -> CMS.ContentTypes.get_record(compiled, id, opts)
        # A dynamic type, one archived since its entry was published included.
        _dynamic -> CMS.get_entry(id, opts)
      end

    case result do
      {:ok, row} -> row
      {:error, error} -> raise error
    end
  end

  # A document just withdrawn, in the trash or not, for the address it was live
  # at. Nil once it is purged.
  defp withdrawn_row(type, id, org_id) do
    # authorize?: false — a withdrawn document is a draft or trash, which the
    # pipeline's actor may not read and should not be granted: that would be the
    # whole corpus. One row, the one whose withdrawal is being dispatched, in
    # its own org; what leaves here is the address it was publicly served at.
    opts = [tenant: org_id, authorize?: false]

    row(type, id, opts) || trashed_row(type, id, opts)
  end

  defp trashed_row(type, id, opts) do
    opts =
      [query: [filter: [id: id], select: [:id | @served], limit: 1]] ++ opts

    trashed =
      case CMS.ContentTypes.get(type, opts[:tenant]) do
        %{source: :compiled} = compiled -> CMS.ContentTypes.list_trashed!(compiled, opts)
        _dynamic -> CMS.list_trashed_entries!(opts)
      end

    List.first(trashed)
  end

  # ── Reporting ──────────────────────────────────────────────────────────────

  @doc """
  What became of `check`: `:in_progress` while more may happen, `:no_answer`
  when it was settled before any look was finished
  (`KilnCMS.Readback.SweepWorker`), and otherwise its state.
  """
  @spec outcome(struct()) :: atom() | KilnCMS.Types.UnknownAtom.t()
  def outcome(%{settled_at: nil}), do: :in_progress
  def outcome(%{state: state}) when state in [:waiting, :acknowledged], do: :no_answer
  def outcome(%{state: state}), do: state

  @doc """
  How long the page took to be right, in milliseconds from the transition, as
  the range it is known to: `from_ms` is the last look that showed it was not
  right yet (0 when none did) and `to_ms` the look that verified it. Nil for a
  check that was not verified.
  """
  @spec elapsed(struct()) :: %{from_ms: non_neg_integer(), to_ms: non_neg_integer()} | nil
  def elapsed(%{verified_at: %DateTime{} = verified_at} = check) do
    since = fn at -> max(DateTime.diff(at, check.transitioned_at, :millisecond), 0) end
    %{from_ms: since.(check.last_stale_at || check.transitioned_at), to_ms: since.(verified_at)}
  end

  def elapsed(_check), do: nil

  @doc """
  The read-back checks of one document, newest transition first, each with its
  endpoint and delivery loaded for their addresses, and how many there are in
  all. `type` is the public type name; `limit` reads only the newest, since each
  carries every look it made.

  Read as the webhook pipeline's actor, whose record it is, and **fails
  closed**: a lost grant raises rather than reading as "never checked".
  """
  @spec for_document(String.t(), Ash.UUID.t(), Ash.ToTenant.t(), pos_integer() | nil) ::
          {[struct()], non_neg_integer()}
  def for_document(type, id, org, limit \\ nil) do
    query = Ash.Query.filter(ReadbackCheck, document_type == ^type and document_id == ^id)

    checks =
      CMS.list_readback_checks!(
        [
          query:
            query
            |> Ash.Query.sort(transitioned_at: :desc, inserted_at: :desc)
            |> Ash.Query.limit(limit)
            |> Ash.Query.load(
              endpoint: Ash.Query.select(WebhookEndpoint, WebhookEndpoint.url_fields()),
              # The copy of the address that outlives the endpoint (#2330).
              delivery: Ash.Query.select(CMS.WebhookDelivery, [:endpoint_url])
            )
        ] ++ read_opts(org)
      )

    # A count cannot tell a refusal from none; the read above has raised by now.
    total =
      if is_nil(limit) or length(checks) < limit,
        do: length(checks),
        else: Ash.count!(query, opts(org))

    {checks, total}
  end

  @doc """
  The read-back numbers for `org` over a window, per check (one approved page
  address, one change):

      %{kind, since, verified, p50_ms, p95_ms, max_ms, in_progress, unresolved,
        unresolved_by, superseded}

  The percentiles are nearest-rank over the verified checks alone, from the
  transition to the look that verified the page. That is an upper bound: the
  page became right some time since the look before. `unresolved` counts the
  checks that ended any other way, split by `outcome/1` in `unresolved_by`;
  they, the ones `in_progress` and the `superseded` are never part of a
  percentile.

  Options: `kind` (`:withdraw`, the default, `:publish` or `:update`), `since`
  (default 7 days ago), by the time of the transition.
  """
  @spec summary(Ash.ToTenant.t(), keyword()) :: map()
  def summary(org, opts \\ []) do
    kind = Keyword.get(opts, :kind, :withdraw)
    since = Keyword.get_lazy(opts, :since, fn -> DateTime.add(DateTime.utc_now(), -7, :day) end)

    checks =
      CMS.list_readback_checks!(
        [
          query:
            ReadbackCheck
            |> Ash.Query.filter(kind == ^kind and transitioned_at >= ^since)
            |> Ash.Query.select([:state, :settled_at, :verified_at, :transitioned_at])
        ] ++ read_opts(org)
      )

    by_outcome = Enum.group_by(checks, &outcome/1)
    times = by_outcome |> Map.get(:verified, []) |> Enum.map(&took_ms/1) |> Enum.sort()

    unresolved =
      by_outcome
      |> Map.drop([:verified, :in_progress, :superseded])
      |> Map.new(fn {outcome, checks} -> {outcome, length(checks)} end)

    %{
      kind: kind,
      since: since,
      verified: length(times),
      p50_ms: Propagation.nearest_rank(times, 50),
      p95_ms: Propagation.nearest_rank(times, 95),
      max_ms: List.last(times),
      in_progress: length(Map.get(by_outcome, :in_progress, [])),
      unresolved: unresolved |> Map.values() |> Enum.sum(),
      unresolved_by: unresolved,
      superseded: length(Map.get(by_outcome, :superseded, []))
    }
  end

  defp took_ms(check),
    do: max(DateTime.diff(check.verified_at, check.transitioned_at, :millisecond), 0)

  @doc "The telemetry event a check emits when it settles."
  @spec telemetry_event() :: [atom()]
  def telemetry_event, do: @event

  @doc false
  # Once per check, from whichever write settled it: every one of them filters
  # on `settled_at`. After the commit when there is one to wait for.
  #
  # `elapsed_ms` is left out, not nil, when the page was not verified
  # (`KilnCMS.Propagation` does the same, for the reporters that read it).
  @spec report_settled(struct()) :: :ok
  def report_settled(%{settled_at: nil}), do: :ok

  def report_settled(check) do
    outcome = outcome(check)

    measurements =
      if outcome == :verified, do: %{count: 1, elapsed_ms: took_ms(check)}, else: %{count: 1}

    KilnCMS.AfterCommit.run(fn ->
      :telemetry.execute(@event, measurements, %{
        kind: check.kind,
        state: outcome,
        org_id: check.org_id
      })

      if outcome == :verified, do: StillShownNotice.resolve(check)
    end)

    :ok
  end

  # ── Plumbing ───────────────────────────────────────────────────────────────

  @doc false
  # `authorize_with: :error` (#1659): a refused read must not read as "no
  # target", "no earlier check" or "the target is gone".
  @spec read_opts(String.t()) :: keyword()
  def read_opts(org_id), do: [authorize_with: :error] ++ opts(org_id)

  @doc false
  @spec opts(String.t()) :: keyword()
  def opts(org_id), do: [actor: Webhooks.system(), tenant: org_id]

  # A stale record is one somebody else settled first, which is what its
  # filter is for.
  defp settled_or_raise({:ok, check}), do: report_settled(check)
  defp settled_or_raise({:error, error}), do: if(stale?(error), do: :ok, else: raise(error))

  @doc false
  @spec stale?(term()) :: boolean()
  def stale?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &is_struct(&1, Ash.Error.Changes.StaleRecord))

  def stale?(_error), do: false

  # Exits and throws too: a connection pool that times out exits, and this runs
  # inside a publish and a delivery.
  defp guarded(what, fun) do
    fun.()
    :ok
  rescue
    error ->
      Logger.error("Read-back: #{what}: " <> Exception.message(error))
      :ok
  catch
    kind, _reason ->
      Logger.error("Read-back: #{what}: #{kind}")
      :ok
  end
end
