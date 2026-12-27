defmodule KilnCMS.Security.Changes.RecordRegistration do
  @moduledoc """
  The audit events (#2241) of registration approval (#2251), on
  `OrgMembership`'s registration actions. Built on
  `KilnCMS.Security.Changes.Record`, in the transaction, so the event commits or
  rolls back with the row:

    * `:queue_registration` — `:registration_queued` (`method`: how the account
      was registered, `password` or `site_sso`, from the action's argument);
    * `:register_member` (ADR 0118) — `:member_registered`, with the same
      `method`: a site that needs no approval;
    * `:approve_registration` — `:registration_approved` (`role`: the tier the
      membership now grants, `via`: `queue`, the console's decision);
    * `:approve_registration_by_invitation` — `:registration_approved` too
      (#2514), `via`: `invitation` when an invitation was accepted, `added` when
      a platform admin added the address directly;
    * `:reject_registration` — `:registration_rejected` (`outcome`: `kept`, the
      account and its row stay; or `erased`, #2514, the site erases unconfirmed
      rejected accounts and this one was erased in the same transaction, by
      `Changes.EraseRejectedAccount`, declared before this change so its hook
      has run). An erased rejection has **no target**: the event is recorded
      after the erasure, and naming the tombstone would only point at an
      account that no longer identifies anyone. A row rejected by a bulk
      rejection (#2515) also carries `bulk: true`;
    * `:expire_registration` (#2515) — `:registration_rejected` too, with
      `outcome`: `kept` (the expiry never erases) and `expired: true`: the
      site's `expire_unconfirmed_after_days` turned an unconfirmed applicant
      away, and the actor is the system;
    * `:requeue_expired_registration` (#2515) — `:registration_queued` again,
      with `requeued: true` and no `method`: a row the expiry turned away
      waits again because the applicant confirmed their address. The actor
      is the system (the confirmation link re-queues it) or the applicant
      (who asked on `/account`). Without `method` it raises no
      `registration_pending` alert of its own; the confirmation's
      `registration_confirmed` does that.

  None of them is a `role_granted`: a queued row grants nothing, and approving
  one is recorded as what it is. The target is the applicant, and the event
  lands in the log of the org the membership names, whichever host the deciding
  admin is on. A queued registration has no acting person (the actor is the
  system); a decision records the admin who made it.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.Changes.ResolveRegistrationInvitation
  alias KilnCMS.Security.Changes.Record

  @impl true
  def change(changeset, _opts, context) do
    Record.change(
      changeset,
      [
        type: &type/2,
        tenant: fn record, _changeset -> record.organization_id end,
        target: &target/2,
        metadata: &metadata/2
      ],
      context
    )
  end

  defp target(record, %{action: %{name: :reject_registration}}) do
    if outcome(record) == :erased, do: nil, else: {"user", record.user_id}
  end

  defp target(record, _changeset), do: {"user", record.user_id}

  # `EraseRejectedAccount` puts the outcome on the record; anything else kept it.
  defp outcome(record) do
    if record.__metadata__[:registration_outcome] == :erased, do: :erased, else: :kept
  end

  defp type(_record, %{action: %{name: :register_member}}), do: :member_registered

  defp type(_record, %{action: %{name: name}})
       when name in [:queue_registration, :requeue_expired_registration],
       do: :registration_queued

  defp type(_record, %{action: %{name: name}})
       when name in [:approve_registration, :approve_registration_by_invitation],
       do: :registration_approved

  defp type(_record, %{action: %{name: name}})
       when name in [:reject_registration, :expire_registration],
       do: :registration_rejected

  defp type(_record, _changeset), do: nil

  defp metadata(_record, %{action: %{name: name}} = changeset)
       when name in [:queue_registration, :register_member],
       do: %{"method" => to_string(Ash.Changeset.get_argument(changeset, :method))}

  defp metadata(record, %{action: %{name: :approve_registration}}),
    do: %{"role" => record.role, "via" => "queue"}

  # `via` as `ResolveRegistrationInvitation` read it from the invitation (#2515).
  defp metadata(record, %{action: %{name: :approve_registration_by_invitation}} = changeset) do
    via =
      case ResolveRegistrationInvitation.facts(changeset) do
        %{via: via} -> to_string(via)
        nil -> nil
      end

    %{"role" => record.role, "via" => via}
  end

  # `bulk` (#2515): one row of a bulk rejection
  # (`KilnCMS.Accounts.Registrations.bulk_reject/3`), which sets it in the
  # action's context — never an argument a caller could assert.
  defp metadata(record, %{action: %{name: :reject_registration}} = changeset) do
    base = %{"outcome" => to_string(outcome(record))}
    if changeset.context[:registration_bulk] == true, do: Map.put(base, "bulk", true), else: base
  end

  # The expiry (#2515) never erases, so the account is always kept.
  defp metadata(_record, %{action: %{name: :expire_registration}}),
    do: %{"outcome" => "kept", "expired" => true}

  defp metadata(_record, %{action: %{name: :requeue_expired_registration}}),
    do: %{"requeued" => true}

  defp metadata(_record, _changeset), do: %{}
end
