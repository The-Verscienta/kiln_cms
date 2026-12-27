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

  ## The credential is judged again, under the lock

  The plug admitted the credential before this transaction began, and an
  admin may have revoked it since. So once the request's lock is held, the
  credential is read again (`:live_by_id`, as
  `KilnCMS.Security.upgrades_system/0`, on the database's clock), and a
  credential that is no longer live claims nothing, a repeat of its own
  earlier claim included: `:credential_not_live`. A read that is refused or
  fails fails the claim.

  With `KilnCMS.Security.UpdaterCredential`'s `:revoke`, which writes
  `revoked_at` and then locks the row holding the slot in one transaction,
  that leaves no order in which a revoked credential holds an open request.
  If the claim has the request's lock first, it commits, and the revoke,
  which waited for that lock, sees the claim and releases it. If the revoke
  has it first, the claim waits, and its read here, a new statement after
  the revoke committed, finds the credential revoked.
  """
  use Ash.Resource.Change

  alias KilnCMS.Security
  alias KilnCMS.Security.Errors.UpgradeRequestRefused
  alias KilnCMS.Security.Updater
  alias KilnCMS.Security.UpgradeRequest
  alias KilnCMS.Security.UpgradeRequest.Clock

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, fn %{data: request} = changeset ->
      now = Clock.now()
      claim_id = Ash.Changeset.get_argument(changeset, :claim_id)

      case request |> judge(claim_id, context.actor, now) |> while_live(context.actor) do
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

        {:error, error} ->
          Ash.Changeset.add_error(changeset, error)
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

  # A verdict that would hand the request to the credential, or answer it
  # as its holder, stands only while the credential is live.
  defp while_live({:refuse, _reason} = refusal, _actor), do: refusal

  defp while_live(verdict, %Updater{credential_id: credential_id}) do
    case Security.live_updater_credential(credential_id,
           actor: Security.upgrades_system(),
           authorize_with: :error
         ) do
      {:ok, %{id: ^credential_id}} -> verdict
      {:ok, nil} -> {:refuse, :credential_not_live}
      {:error, error} -> {:error, error}
    end
  end

  defp same_claim?(request, claim_id, credential_id),
    do: request.claim_id == claim_id and request.claimed_by_credential_id == credential_id
end
