defmodule KilnCMS.Billing.Subscriptions do
  @moduledoc """
  Provider event → membership transition.

  ## The one rule

  **The audience follows the mapped status, and the status follows the provider.**
  Everything the acceptance criteria ask for falls out of that:

    * *Pay and read immediately* — `checkout.session.completed` retrieves the
      subscription and applies its status in the same pass, so the happy path
      activates on one event instead of waiting for a follow-up.
    * *Cancellation revokes at period end without admin involvement* — with
      `cancel_at_period_end`, the provider keeps `status: "active"` for the whole
      paid period and fires `customer.subscription.deleted` when it lapses. So
      following the provider's status *is* "revoke at period end", with **no local
      timer**. `current_period_end` is stored for display only; a second clock here
      would mean two sources of truth.
    * *Immediate cancellation* revokes at once, because the provider says
      `deleted` at once.

  ## Handled events

  Four, allowlisted; everything else is acked and ignored so a
  misconfigured provider endpoint sending forty event types cannot fill the table.

  | Event | Effect |
  |---|---|
  | `checkout.session.completed` | store provider ids, then apply the retrieved subscription's status |
  | `customer.subscription.updated` | the workhorse: renewals, dunning, cancel-at-period-end flips, reactivations |
  | `customer.subscription.deleted` | terminal `:canceled` |
  | `invoice.payment_failed` | `:past_due`, and **only** from `:active` |

  `invoice.payment_failed` is belt, not authority: `customer.subscription.updated`
  is the authoritative source, and handling both without the from-`:active` guard
  would let a late-arriving invoice event demote a subscription the member has
  already fixed.

  ## Late, retried and foreign events (#2749)

  Metadata resolves an event to a membership row, not to a subscription, and the
  provider delivers late and retries. Before anything is written,
  `KilnCMS.Billing.EventGuard` ignores an event that is older than the last one
  applied to the same subscription (`:out_of_order`), one about a different
  subscription than a paying row holds (`:other_subscription`, logged at
  warning), a different subscription taking over a dead row without being
  newer, and any event for a `:comped` row (logged at warning: a comp over a
  row the provider may still bill is refused, #3156, but a row comped before
  that may still be billed, and its operator cancels the provider subscription
  in the provider's dashboard). The row stores the provider's
  `created` stamp (`last_provider_event_at`); a state retrieved at checkout is
  newer than any event and is stamped with the checkout event's own `created` instead. The
  action repeats the check under the row lock
  (`KilnCMS.Billing.Changes.GuardProviderEvent`). Ignored events are acked.

  ## Reconcile (#3304)

  `reconcile/1` applies a subscription retrieved from the provider for a row
  whose events were lost (`KilnCMS.Billing.ReconcileWorker`), through the same
  check and write as an event whose `created` is the retrieval time: the local
  clock, to the second, read just before the call. It is newer than any event
  created before the retrieval, which the retrieved state already includes,
  and it is ordered rather than exempt (unlike checkout's `:live`), so an event
  applied while the call was in flight is not overwritten. The tension is the
  clock: events carry the provider's `created`, so a local clock ahead of the
  provider's makes an event created in the seconds after the retrieval look
  older than the stamp, and the guard ignores it; a local clock behind makes
  the reconcile look older than an event already applied, and it is ignored
  until the sweep asks about the row again, about 6 hours later. The docs ask
  for a synchronized clock.

  Deliberately unhandled: `invoice.paid` / `invoice.payment_succeeded` (a renewal
  already arrives as `subscription.updated` carrying the new period) and
  `customer.subscription.created` (checkout's completion plus the retrieve covers
  it).
  """
  require Logger

  alias KilnCMS.Billing
  alias KilnCMS.Billing.Changes.SettleErasedAccount
  alias KilnCMS.Billing.EventGuard

  @handled ~w(
    checkout.session.completed
    customer.subscription.updated
    customer.subscription.deleted
    invoice.payment_failed
  )

  # Provider subscription status → local membership status.
  @status_map %{
    "trialing" => :active,
    "active" => :active,
    "past_due" => :past_due,
    # Dunning is exhausted — keeping access here would be indefinite free service.
    "unpaid" => :canceled,
    "incomplete" => :incomplete,
    "incomplete_expired" => :canceled,
    "canceled" => :canceled,
    # A paused subscription is not being paid for.
    "paused" => :canceled
  }

  @doc "The event types this module acts on; everything else is ignored."
  @spec handled_types() :: [String.t()]
  def handled_types, do: @handled

  @doc "Whether `type` is one of the handled event types."
  @spec handled?(String.t()) :: boolean()
  def handled?(type), do: type in @handled

  @doc "Map a provider subscription status onto a membership status."
  @spec membership_status(String.t()) :: atom() | nil
  def membership_status(provider_status), do: Map.get(@status_map, provider_status)

  @doc """
  Apply a verified event to its membership.

  Returns `{:ok, membership}` when state was applied, `{:ignored, reason}` when the
  event is not actionable (an unhandled type, a non-subscription checkout, an
  unresolvable membership), or `{:error, reason}` for a transient failure the
  caller should retry.
  """
  @spec apply(map()) ::
          {:ok, struct()} | {:ignored, atom() | String.t()} | {:error, term()}
  def apply(%{"type" => type} = event) do
    if handled?(type), do: dispatch(type, event), else: {:ignored, :unhandled_type}
  end

  def apply(_event), do: {:ignored, :malformed_event}

  defp dispatch("checkout.session.completed", event) do
    session = object(event)

    # Only subscription checkouts create memberships; a one-off payment mode is
    # not something this feature sells.
    if session["mode"] == "subscription" do
      complete_checkout(session, event)
    else
      {:ignored, :not_a_subscription}
    end
  end

  defp dispatch("customer.subscription.deleted", event) do
    subscription = object(event)

    with {:ok, membership} <- Billing.Webhooks.resolve(event) do
      apply_state(
        membership,
        %{
          status: :canceled,
          provider_subscription_id: subscription["id"],
          cancel_at_period_end: false
        },
        event
      )
    end
  end

  defp dispatch("customer.subscription.updated", event) do
    subscription = object(event)

    with {:ok, membership} <- Billing.Webhooks.resolve(event),
         {:ok, status} <- event_status(subscription) do
      apply_state(
        membership,
        %{
          status: status,
          provider_subscription_id: subscription["id"],
          provider_customer_id: customer_id(subscription),
          current_period_end: period_end(subscription, membership, subscription["id"]),
          cancel_at_period_end: !!subscription["cancel_at_period_end"]
        },
        event
      )
    end
  end

  defp dispatch("invoice.payment_failed", event) do
    with {:ok, membership} <- Billing.Webhooks.resolve(event) do
      # Only ever a demotion from :active. `customer.subscription.updated` is the
      # authority; without this guard a late invoice event could demote a
      # subscription the member already repaired.
      if membership.status == :active do
        apply_state(membership, %{status: :past_due}, event)
      else
        {:ignored, :not_active}
      end
    end
  end

  # Checkout completion carries the ids but not a usable status, so retrieve the
  # subscription and apply what the provider actually says. One extra API call
  # buys a one-event happy path.
  defp complete_checkout(session, event) do
    with {:ok, membership} <- Billing.Webhooks.resolve(event),
         subscription_id = subscription_id(session),
         {:ok, subscription} <- retrieve(subscription_id),
         {:ok, status} <- event_status(subscription) do
      apply_state(
        membership,
        %{
          status: status,
          provider_customer_id: session["customer"] || customer_id(subscription),
          provider_subscription_id: subscription_id,
          current_period_end: period_end(subscription, membership, subscription_id),
          cancel_at_period_end: !!subscription["cancel_at_period_end"]
        },
        event,
        :live
      )
    end
  end

  defp retrieve(nil), do: {:ignored, :no_subscription_on_session}

  defp retrieve(subscription_id) do
    with {:ok, config} <- Billing.credentials() do
      Billing.provider().retrieve_subscription(subscription_id, config)
    end
  end

  @doc """
  Bring a membership in line with its subscription as the provider reports it
  now (#3304). The reconcile sweep's step (`KilnCMS.Billing.ReconcileWorker`),
  for a row whose provider events were lost.

  Retrieves the stored subscription, maps its status, and applies it through
  the same check and write as a delivered event, ordered like one whose
  `created` is the moment before the retrieval (local clock, to the second),
  never an old event's: an event applied while the call was in flight wins.
  Nothing local is invented: a period that ended moves the row only as far as
  the provider says it has.

  Returns `{:ok, membership}` when state was written, `{:unchanged, membership}`
  when the provider reports what the row already holds (nothing is written, so
  the trail gets no row), `{:ignored, reason}` when there is nothing to apply
  (the provider does not know the subscription, `{:unknown_status, status}`,
  the guard's verdict, or `:erased_account`, whose row erasure settled), or
  `{:error, reason}` for a failure. The sweep asks again after about 6 hours,
  or 1 hour after a failure.

  Logs nothing: the same row can be ignored for the same reason on every run,
  so the sweep decides what is worth a warning (#3878). A delivered event's
  warnings are `apply/1`'s.
  """
  @spec reconcile(struct()) ::
          {:ok, struct()}
          | {:unchanged, struct()}
          | {:ignored, atom() | {:unknown_status, term()}}
          | {:error, term()}
  def reconcile(%{provider_subscription_id: subscription_id} = membership)
      when is_binary(subscription_id) do
    # Taken BEFORE the provider call: the retrieved state is at least this
    # new, and an event the provider creates during the round trip is not
    # older than it. Ordered like an event, not exempt like checkout's `:live`
    # state: a cancellation the webhook worker applies while the call is in
    # flight stamps the row with its own `created`, and the guard under the
    # row lock then ignores this older (or same-second) non-terminal state
    # instead of reviving the canceled member.
    retrieved_at = DateTime.truncate(DateTime.utc_now(), :second)

    with {:ok, subscription} <- retrieve_for_reconcile(subscription_id),
         {:ok, status} <- status_of(subscription) do
      attrs = %{
        status: status,
        provider_subscription_id: subscription_id,
        provider_customer_id: customer_id(subscription) || membership.provider_customer_id,
        current_period_end: period_end(subscription, membership, subscription_id),
        cancel_at_period_end: !!subscription["cancel_at_period_end"]
      }

      if unchanged?(membership, attrs) do
        {:unchanged, membership}
      else
        target = %{
          kind: :event,
          subscription_id: subscription_id,
          created_at: retrieved_at,
          target_status: status
        }

        write_reconciled(membership, attrs, target)
      end
    end
  end

  def reconcile(_membership), do: {:ignored, :no_subscription}

  defp write_reconciled(membership, attrs, target) do
    with :ok <- check(membership, target),
         {:ok, written} <- write_state(membership, attrs, target, nil, :reconcile) do
      if SettleErasedAccount.settled?(written),
        do: {:ignored, :erased_account},
        else: {:ok, written}
    end
  end

  defp retrieve_for_reconcile(subscription_id) do
    case retrieve(subscription_id) do
      {:error, {:http_status, 404, _body}} -> {:ignored, :subscription_not_found}
      other -> other
    end
  end

  defp unchanged?(membership, attrs) do
    Enum.all?(attrs, fn
      {:current_period_end, value} -> same_time?(membership.current_period_end, value)
      {key, value} -> Map.get(membership, key) == value
    end)
  end

  defp same_time?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq
  defp same_time?(a, b), do: a == b

  # `kind` is `:event` for a delivered event and `:live` for a state retrieved
  # from the provider just now (checkout completion): that is newer than any
  # event, so it is exempt from the stale check and stamped with the retrieval
  # time instead of the session's `created`.
  defp apply_state(membership, attrs, event, kind \\ :event) do
    target = %{
      kind: kind,
      subscription_id: event_subscription_id(event),
      created_at: created_at(event),
      target_status: attrs.status
    }

    warn_unordered(target, event)

    case check(membership, target) do
      :ok ->
        write_state(membership, attrs, target, event["id"], nil)

      {:ignored, reason} = ignored ->
        warn_ignored(reason, membership, target, event)
        ignored
    end
  end

  # `source` tags the trail row of a transition no provider event caused
  # (`:reconcile`); nil for a delivered event, whose id is the provenance.
  defp write_state(membership, attrs, target, event_id, source) do
    attrs = Map.put(attrs, :provider_event_id, event_id)

    # As the billing system actor (#1659): `Membership` closes
    # `:apply_provider_state` to every person and admits this actor by name.
    # A refusal is an `{:error, _}`, which the worker records and retries.
    #
    # The action repeats the check under the row lock
    # (`Changes.GuardProviderEvent`) and reports a superseded event as
    # metadata on the row it returns.
    membership
    |> Billing.apply_provider_state(
      attrs
      |> put_stamp(stamp(target))
      |> Map.put(:event_kind, target.kind)
      |> Map.put(:event_subscription_id, target.subscription_id)
      |> Map.put(:event_created_at, target.created_at)
      |> put_source(source),
      actor: Billing.system(),
      tenant: membership.org_id
    )
    |> ignored_or_ok()
  end

  defp check(membership, target) do
    case EventGuard.check(membership, target) do
      :ok -> :ok
      {:ignore, reason} -> {:ignored, reason}
    end
  end

  defp warn_unordered(%{kind: :event, created_at: nil}, event) do
    Logger.warning(
      "billing: event #{inspect(event["id"])} carries no usable `created`; " <>
        "applying it without an ordering check."
    )
  end

  defp warn_unordered(_target, _event), do: :ok

  # An operator signal: the provider is still billing a subscription this
  # membership does not hold, or an event arrived for an abandoned one.
  defp warn_ignored(:other_subscription, membership, target, event) do
    Logger.warning(
      "billing: ignoring #{inspect(event["type"])} #{inspect(event["id"])} for " <>
        "subscription #{inspect(target.subscription_id)}; membership #{membership.id} " <>
        "holds #{inspect(membership.provider_subscription_id)}."
    )
  end

  # The provider may still be billing this member: a comp over a billed row is
  # refused now (#3156), but a row comped before that keeps its subscription.
  # The operator cancels it in the provider's dashboard.
  defp warn_ignored(:comped_not_provider_managed, membership, target, event) do
    Logger.warning(
      "billing: ignoring #{inspect(event["type"])} #{inspect(event["id"])} for " <>
        "subscription #{inspect(target.subscription_id)}: membership #{membership.id} " <>
        "is comped and not provider-managed."
    )
  end

  defp warn_ignored(_reason, _membership, _target, _event), do: :ok

  defp put_source(attrs, nil), do: attrs
  defp put_source(attrs, source), do: Map.put(attrs, :source, source)

  # An event with no usable `created` leaves the stamp where it was.
  defp put_stamp(attrs, nil), do: attrs
  defp put_stamp(attrs, stamp), do: Map.put(attrs, :last_provider_event_at, stamp)

  # Both clocks the stamp is later compared with are the provider's, in whole
  # seconds. A retrieved state is stamped with the checkout event's `created`;
  # the local clock (microseconds, possibly ahead) would make a same-second
  # later event look older and drop it, a `canceled` among them. Without a
  # `created`, now truncated to the second is the best available.
  defp stamp(%{kind: :live, created_at: nil}), do: DateTime.truncate(DateTime.utc_now(), :second)
  defp stamp(%{created_at: nil}), do: nil
  defp stamp(%{created_at: created_at}), do: created_at

  defp ignored_or_ok({:ok, membership}) do
    case Ash.Resource.get_metadata(membership, :event_ignored) do
      nil -> {:ok, membership}
      reason -> {:ignored, reason}
    end
  end

  defp ignored_or_ok(other), do: other

  # The event's own `created`, in seconds. Missing or not an integer: `nil`,
  # accepted without an ordering check.
  defp created_at(%{"created" => seconds}) when is_integer(seconds) and seconds >= 0,
    do: DateTime.from_unix!(seconds)

  defp created_at(_event), do: nil

  # The subscription an event is about. `invoice.payment_failed` carries it on
  # the invoice: at `parent.subscription_details.subscription` on the pinned
  # `2025-04-30.basil` API, at `subscription` before it.
  defp event_subscription_id(%{"type" => "customer.subscription." <> _} = event),
    do: id_of(object(event)["id"])

  defp event_subscription_id(event) do
    case object(event) do
      %{"parent" => %{"subscription_details" => %{"subscription" => sub}}} -> id_of(sub)
      %{"subscription" => sub} -> id_of(sub)
      _object -> nil
    end
  end

  defp id_of(id) when is_binary(id), do: id
  defp id_of(%{"id" => id}) when is_binary(id), do: id
  defp id_of(_other), do: nil

  # `status_of/1` for a delivered event: warns, and answers a bare reason,
  # which the webhook worker stores as text.
  defp event_status(subscription) do
    case status_of(subscription) do
      {:ignored, {:unknown_status, provider_status}} ->
        Logger.warning(
          "billing: unknown provider subscription status #{inspect(provider_status)}"
        )

        {:ignored, :unknown_status}

      other ->
        other
    end
  end

  defp status_of(%{"status" => provider_status}) do
    case membership_status(provider_status) do
      nil -> {:ignored, {:unknown_status, provider_status}}
      status -> {:ok, status}
    end
  end

  defp status_of(_subscription), do: {:ignored, :no_status}

  defp object(%{"data" => %{"object" => object}}) when is_map(object), do: object
  defp object(_event), do: %{}

  # `subscription` is an id when unexpanded and an object when expanded.
  defp subscription_id(%{"subscription" => %{"id" => id}}), do: id
  defp subscription_id(%{"subscription" => id}) when is_binary(id), do: id
  defp subscription_id(_session), do: nil

  defp customer_id(%{"customer" => %{"id" => id}}), do: id
  defp customer_id(%{"customer" => id}) when is_binary(id), do: id
  defp customer_id(_subscription), do: nil

  # A subscription without a period end never clears the stored one (#3878):
  # the sweep finds a lapsed row by it. Only while it is the stored
  # subscription's; another subscription's date says nothing about this one.
  defp period_end(subscription, membership, subscription_id) do
    period_end(subscription) ||
      if(membership.provider_subscription_id == subscription_id,
        do: membership.current_period_end
      )
  end

  # Stripe moved the period end onto each subscription item; accept both shapes so
  # a version bump can't silently null the member's renewal date.
  defp period_end(%{"current_period_end" => seconds}) when is_integer(seconds),
    do: DateTime.from_unix!(seconds)

  defp period_end(%{"items" => %{"data" => [%{"current_period_end" => seconds} | _rest]}})
       when is_integer(seconds),
       do: DateTime.from_unix!(seconds)

  defp period_end(_subscription), do: nil
end
