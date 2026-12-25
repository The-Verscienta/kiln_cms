defmodule KilnCMS.Security.UpdaterCredential.Changes.Revoke do
  @moduledoc """
  The stamp of `KilnCMS.Security.UpdaterCredential`'s `:revoke`, judged on
  the row **as locked** (it runs in a `before_action`, declared after
  `get_and_lock_for_update()`):

    * not revoked: `revoked_at` is set, and the changeset's context says so
      (`updater_credential_revoked_now?`), which is what records the event;
    * already revoked: answered with the row as it stands. Nothing is
      written and no event is recorded, and the first `revoked_at` is kept.

  ## What a revocation releases

  A credential that claimed the open `KilnCMS.Security.UpgradeRequest` holds
  the one slot until the claim runs out, and an admin cannot cancel a
  claimed request. So a first revoke also gives that claim up, in the same
  transaction: the row holding the slot is locked (`:slot_for_update`) and,
  when this credential claimed it, marked `:expired` (`:release`, which
  records `upgrade_request_expired` with `reason: credential_revoked`), both
  as `KilnCMS.Security.upgrades_system/0`. A new request can then be made
  at once. A pending request, and one another credential claimed, are left
  alone. A read or a release that is refused or fails fails the revoke, and
  nothing commits. A second revoke releases nothing.
  """
  use Ash.Resource.Change

  alias KilnCMS.Security

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.before_action(&stamp/1)
    |> Ash.Changeset.after_action(&release/2)
  end

  defp stamp(%{data: credential} = changeset) do
    if is_nil(credential.revoked_at) do
      changeset
      |> Ash.Changeset.set_context(%{updater_credential_revoked_now?: true})
      |> Ash.Changeset.force_change_attribute(:revoked_at, DateTime.utc_now())
    else
      Ash.Changeset.set_result(changeset, {:ok, credential})
    end
  end

  defp release(changeset, credential) do
    if changeset.context[:updater_credential_revoked_now?] == true do
      with :ok <- release_claims(credential.id, changeset), do: {:ok, credential}
    else
      {:ok, credential}
    end
  end

  defp release_claims(credential_id, changeset) do
    with {:ok, holders} <-
           Security.list_upgrade_requests_holding_slot(
             actor: Security.upgrades_system(),
             authorize_with: :error
           ) do
      context = Map.take(changeset.context, [Security.Recorder.context_key()])

      holders
      |> Enum.filter(&(&1.state == :claimed and &1.claimed_by_credential_id == credential_id))
      |> Enum.reduce_while(:ok, fn holder, :ok -> give_up(holder, credential_id, context) end)
    end
  end

  defp give_up(holder, credential_id, context) do
    case Security.release_upgrade_request(holder, %{credential_id: credential_id},
           actor: Security.upgrades_system(),
           context: context
         ) do
      {:ok, _released} -> {:cont, :ok}
      {:error, error} -> {:halt, {:error, error}}
    end
  end
end
