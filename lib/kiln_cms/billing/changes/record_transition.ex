defmodule KilnCMS.Billing.Changes.RecordTransition do
  @moduledoc """
  On any membership status change: stamp the lifecycle timestamps, recompute the
  user's entitlements, append a `KilnCMS.Billing.MembershipEvent` recording the
  status change *and* the audience delta, and — when access started or stopped —
  enqueue the `membership.activated` / `membership.canceled` webhook
  (`KilnCMS.Billing.MembershipWebhooks`).

  None of it happens for an erased account, whose transition
  `KilnCMS.Billing.Changes.SettleErasedAccount` has made a no-op (#2774), nor
  for a provider event that turned out to be superseded under the row lock
  (`KilnCMS.Billing.Changes.GuardProviderEvent`, #2749).

  All four happen in the action's `after_action`, i.e. **inside the same
  transaction** as the status write. If the recompute fails, the status change
  rolls back with it and Oban retries — an entitlement is not best-effort, so this
  deliberately does *not* copy the never-raise `rescue` used by
  `KilnCMS.Governance.Chain.anchor/2` for tamper-evidence anchors.

  One thing it leaves for after the commit: the recompute drops the open sockets
  of a reader whose membership it changed, and they join again at once, so that
  must find the new row. It is held (`KilnCMS.AfterCommit.capture/1`) and
  replayed from the action's `after_transaction`; a rolled-back transition drops
  nobody.

  Doing the recompute here rather than at each call site means every path that
  changes a membership — webhook, comp, reconcile — cannot forget it.

  ## The status it came from

  On an update the from-status is the changeset's row. On `:comp`, a create
  that upserts, the changeset's row is a fresh struct whose status is the
  attribute default, whatever the stored row says (#3300). So on a create the
  stored row is read `FOR UPDATE` in a `before_action`, after the account
  lock (`KilnCMS.Accounts.AccountLock`'s lock order), and its status is the
  from-status. The lock holds the row until the upsert writes it, so no other
  transition can land in between. The account lock is `FOR KEY SHARE`, so it
  does not serialize two writers: when there was no row and the upsert still
  hit one, another transaction (a second comp, or a `:start`) inserted it
  after the read. Its status before this write is unknown, so the action fails
  and rolls back; nothing retries it, and the admin can submit the comp again,
  which then reads the committed row. A comp over an already comped row
  changes no status and records nothing.
  """
  use Ash.Resource.Change

  import Ash.Expr, only: [expr: 1]

  alias KilnCMS.AfterCommit
  alias KilnCMS.Billing
  alias KilnCMS.Billing.Changes.GuardProviderEvent
  alias KilnCMS.Billing.Changes.SettleErasedAccount
  alias KilnCMS.Billing.Entitlements
  alias KilnCMS.Billing.Membership
  alias KilnCMS.Billing.MembershipWebhooks

  # The metadata key the held effects ride on, from `after_action` to
  # `after_transaction`.
  @effects :membership_transition_effects

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> stamp_timestamps()
    |> capture_stored_row()
    |> Ash.Changeset.after_action(fn changeset_now, membership ->
      # An erased account's transition was settled as a no-op
      # (`SettleErasedAccount`, #2774): it changed nothing, so there is
      # nothing to recompute, record, announce or sync. The same goes for a
      # provider event superseded under the lock (#2749).
      if SettleErasedAccount.erased?(changeset_now) or
           GuardProviderEvent.ignored?(changeset_now),
         do: {:ok, membership},
         else: transition_held(changeset_now, membership, context)
    end)
    |> Ash.Changeset.after_transaction(&replay/2)
  end

  defp transition_held(changeset, membership, context) do
    case AfterCommit.capture(fn -> transition(changeset, membership, context) end) do
      {{:ok, membership}, effects} ->
        {:ok, Ash.Resource.put_metadata(membership, @effects, effects)}

      {error, _dropped} ->
        error
    end
  end

  defp replay(_changeset, {:ok, membership}) do
    membership.__metadata__ |> Map.get(@effects, []) |> AfterCommit.replay()
    {:ok, %{membership | __metadata__: Map.delete(membership.__metadata__, @effects)}}
  end

  defp replay(_changeset, result), do: result

  defp transition(changeset, membership, context) do
    with {:ok, from_status} <- from_status(changeset, membership) do
      if unchanged?(from_status, membership.status),
        do: {:ok, membership},
        else: record(changeset, membership, from_status, context)
    end
  end

  # A create (`:comp`'s upsert) reads the row it may land on, under its lock;
  # see the moduledoc. An update's row is `changeset.data`.
  defp capture_stored_row(%{action_type: :create} = changeset) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      if changeset.valid?,
        do: Ash.Changeset.put_context(changeset, :stored_row, lock_stored_row(changeset)),
        else: changeset
    end)
  end

  defp capture_stored_row(changeset), do: changeset

  defp lock_stored_row(changeset) do
    org_id = changeset.tenant || Ash.Changeset.get_attribute(changeset, :org_id)
    user_id = Ash.Changeset.get_attribute(changeset, :user_id)
    tier_id = Ash.Changeset.get_attribute(changeset, :tier_id)

    # Every key of the upsert identity, so the read can only find the row the
    # upsert would land on.
    stored =
      Billing.list_memberships!(
        actor: Billing.system(),
        authorize_with: :error,
        tenant: org_id,
        query: [
          filter: [org_id: org_id, user_id: user_id, tier_id: tier_id],
          lock: :for_update
        ]
      )

    case stored do
      [row] -> %{status: row.status}
      [] -> %{status: nil, insert_id: Ash.Changeset.get_attribute(changeset, :id)}
    end
  end

  defp from_status(%{action_type: :create} = changeset, membership) do
    case changeset.context[:stored_row] do
      %{status: status} when not is_nil(status) ->
        {:ok, status}

      # No row before, and the insert made this one: the status it starts
      # from is the create's default, as a fresh comp has always recorded.
      %{insert_id: id} when id == membership.id ->
        {:ok, changeset.data.status}

      _inserted_by_another_transaction ->
        {:error,
         Ash.Error.Changes.InvalidChanges.exception(
           message: "the membership was created while this change was waiting; retry"
         )}
    end
  end

  defp from_status(changeset, _membership), do: {:ok, changeset.data.status}

  # A comp over a comped row only rewrites the note: access did not change,
  # so there is no transition to record or announce (#3300).
  defp unchanged?(:comped, :comped), do: true
  defp unchanged?(_from, _to), do: false

  defp record(changeset, membership, from_status, context) do
    with {:ok, delta} <- Entitlements.recompute(membership.user_id),
         {:ok, event} <- append_event(changeset, membership, from_status, delta, context),
         {:ok, _job} <- MembershipWebhooks.enqueue(from_status, membership, event.id) do
      # Newsletter bookkeeping rides the same hook so it can't drift from the
      # entitlement recompute. It returns `:ok` even on failure — a mailing-list
      # write must never roll back the transaction that granted access; the
      # nightly reconcile catches anything missed.
      KilnCMS.Newsletter.TierSync.sync_user(membership.user_id, membership.org_id)

      {:ok, membership}
    end
  end

  # `activated_at` marks the first time a membership ever became entitling (so a
  # lapse-and-return keeps the original date). Entitling means any of
  # `Membership.entitling_statuses/0`, so a comp stamps it as a payment does: a
  # member who was only ever comped used to announce `membership.activated`
  # with `activated_at: null` (#3704). `canceled_at` is stamped on every way
  # into the terminal state, so it is the latest cancellation, not the first
  # (#3301). Only an update reaches `:canceled`, so `changeset.data` is the
  # stored row there.
  defp stamp_timestamps(changeset) do
    to_status = Ash.Changeset.get_attribute(changeset, :status)
    now = DateTime.utc_now()

    changeset
    |> stamp_activated_at(Membership.entitling?(to_status), now)
    |> maybe_stamp(
      :canceled_at,
      to_status == :canceled and changeset.data.status != :canceled,
      now
    )
  end

  defp stamp_activated_at(changeset, false, _now), do: changeset

  # `:comp` is a create that upserts, so `changeset.data` is a fresh struct
  # whatever the stored row says. The inserted row takes `now`; on conflict the
  # atomic is evaluated against the stored row (as `:start`'s are), so a row
  # that was ever entitling keeps its first date. `:comp` lists `:activated_at`
  # in its `upsert_fields` for this.
  defp stamp_activated_at(%{action_type: :create} = changeset, true, now) do
    changeset
    |> Ash.Changeset.force_change_attribute(:activated_at, now)
    |> Ash.Changeset.atomic_update(
      :activated_at,
      expr(if is_nil(activated_at), do: ^now, else: activated_at)
    )
  end

  defp stamp_activated_at(changeset, true, now),
    do: maybe_stamp(changeset, :activated_at, is_nil(changeset.data.activated_at), now)

  defp maybe_stamp(changeset, _field, false, _value), do: changeset

  defp maybe_stamp(changeset, field, true, value),
    do: Ash.Changeset.force_change_attribute(changeset, field, value)

  defp append_event(changeset, membership, from_status, delta, context) do
    Billing.append_membership_event(
      %{
        membership_id: membership.id,
        user_id: membership.user_id,
        tier_id: membership.tier_id,
        kind: kind(from_status, membership.status, delta),
        from_status: from_status,
        to_status: membership.status,
        audiences_added: delta.added,
        audiences_removed: delta.removed,
        provider_event_id: Ash.Changeset.get_argument(changeset, :provider_event_id),
        # Non-nil only when a human caused it — i.e. an admin comp. Webhook-driven
        # transitions run as the system actor (no `:id`), and their provenance is
        # the event id above.
        actor_id: actor_id(context.actor),
        note: membership.note,
        metadata: metadata(changeset)
      },
      # The trail is append-only to every person; `MembershipEvent` admits the
      # billing system actor by name (#1402, #1659). A refused append fails
      # this `after_action`, so the transition rolls back and is retried —
      # an entitlement change is never committed without its trail row.
      actor: Billing.system(),
      tenant: membership.org_id
    )
  end

  # A transition no provider event caused says what did (#3304): the reconcile
  # sweep's carries `%{"source" => "reconcile"}`, since its `provider_event_id`
  # is nil like an admin comp's. `:comp` and `:uncomp` have no such argument.
  defp metadata(changeset) do
    case Map.get(changeset.arguments, :source) do
      nil -> %{}
      source -> %{"source" => Atom.to_string(source)}
    end
  end

  # `%KilnCMS.SystemActor{}` (#1402) has no `:id` — `context.actor.id` on it
  # raised a `KeyError` inside this after_action and rolled the transition back.
  # A system-driven transition is recorded like an actorless webhook one.
  defp actor_id(%{id: id}), do: id
  defp actor_id(_actor), do: nil

  # A renewal is an `:active -> :active` transition that moved the period end; it
  # is worth its own kind so the trail distinguishes "kept paying" from
  # "re-subscribed after cancelling".
  defp kind(:active, :active, _delta), do: :renewed
  defp kind(_from, :active, _delta), do: :activated
  defp kind(_from, :past_due, _delta), do: :past_due
  defp kind(:comped, :canceled, _delta), do: :uncomped
  defp kind(_from, :canceled, _delta), do: :canceled
  defp kind(_from, :comped, _delta), do: :comped
  defp kind(_from, :incomplete, _delta), do: :started
  defp kind(_from, _to, _delta), do: :reconciled
end
