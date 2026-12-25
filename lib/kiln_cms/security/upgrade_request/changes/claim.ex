defmodule KilnCMS.Security.UpgradeRequest.Changes.Claim do
  @moduledoc """
  The guard and the stamp of `KilnCMS.Security.UpgradeRequest`'s `:claim`,
  judged on the row **as locked** (it runs in a `before_action`, declared
  after `get_and_lock_for_update()`) and on the database's clock:

    * pending and open: claimed. `claimed_at`, the `claim_id` argument, the
      actor's credential and a new `expires_at`
      (`KilnCMS.Security.UpgradeRequest.claimed_ttl_s/0` from now) are set;
    * claimed and open, under the same `claim_id` by the same credential:
      answered with the row as it stands. Nothing is written and no event is
      recorded, so an updater whose first answer was lost gets it again;
    * claimed and open, under another claim id or by another credential:
      refused, `:claimed_by_another`;
    * anything else (cancelled, expired, closed, a state this release
      doesn't know, or out of time): refused, `:not_open`.

  The credential comes from the actor (`KilnCMS.Security.Updater`), never
  from input. An actor without one is refused whatever the policy said.
  """
  use Ash.Resource.Change

  alias KilnCMS.Security.Errors.UpgradeRequestRefused
  alias KilnCMS.Security.Updater
  alias KilnCMS.Security.UpgradeRequest
  alias KilnCMS.Security.UpgradeRequest.Clock

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, fn %{data: request} = changeset ->
      now = Clock.now()
      claim_id = Ash.Changeset.get_argument(changeset, :claim_id)

      case judge(request, claim_id, context.actor, now) do
        {:claim, credential_id} ->
          changeset
          |> Ash.Changeset.force_change_attribute(:state, :claimed)
          |> Ash.Changeset.force_change_attribute(:claimed_at, now)
          |> Ash.Changeset.force_change_attribute(:claim_id, claim_id)
          |> Ash.Changeset.force_change_attribute(:claimed_by_credential_id, credential_id)
          |> Ash.Changeset.force_change_attribute(
            :expires_at,
            DateTime.add(now, UpgradeRequest.claimed_ttl_s(), :second)
          )

        :replay ->
          changeset
          |> Ash.Changeset.set_context(%{upgrade_request_replayed?: true})
          |> Ash.Changeset.set_result({:ok, request})

        {:refuse, reason} ->
          Ash.Changeset.add_error(changeset, UpgradeRequestRefused.exception(reason: reason))
      end
    end)
  end

  defp judge(request, claim_id, %Updater{credential_id: credential_id}, now)
       when is_binary(credential_id) do
    cond do
      not UpgradeRequest.open?(request, now) -> {:refuse, :not_open}
      request.state == :pending -> {:claim, credential_id}
      same_claim?(request, claim_id, credential_id) -> :replay
      true -> {:refuse, :claimed_by_another}
    end
  end

  defp judge(_request, _claim_id, _actor, _now), do: {:refuse, :not_open}

  defp same_claim?(request, claim_id, credential_id),
    do: request.claim_id == claim_id and request.claimed_by_credential_id == credential_id
end
