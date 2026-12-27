defmodule KilnCMS.Security.UpgradeRequest.Changes.TakeSlot do
  @moduledoc """
  Takes the one slot for a new `KilnCMS.Security.UpgradeRequest`, in
  `:request`'s own transaction.

  Before the insert it locks the row holding the slot, if there is one
  (`:slot_for_update`, as `KilnCMS.Security.upgrades_system/0`), and judges
  it on the database's clock: a row whose time ran out is marked `:expired`
  (`:expire`, which records its event) and the insert goes on; a row still
  open refuses the request with
  `KilnCMS.Security.Errors.UpgradeRequestRefused` (`:already_open`). A read
  that is refused or fails refuses the request too.

  Two requests that start in the same instant both find no row to lock. The
  partial unique index (`:one_open`) stops the second insert, and the
  `after_transaction` hook here turns that violation into the same
  `:already_open` error.

  It also stamps `expires_at`: the database's clock plus
  `KilnCMS.Security.UpgradeRequest.pending_ttl_s/0`.
  """
  use Ash.Resource.Change

  alias KilnCMS.Security
  alias KilnCMS.Security.Errors.UpgradeRequestRefused
  alias KilnCMS.Security.UpgradeRequest
  alias KilnCMS.Security.UpgradeRequest.Clock

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.before_action(&take/1)
    |> Ash.Changeset.after_transaction(&already_open/2)
  end

  defp take(changeset) do
    case free_slot() do
      :ok ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :expires_at,
          DateTime.add(Clock.now(), UpgradeRequest.pending_ttl_s(), :second)
        )

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  # The clock is read once the holder's lock is held, so a request that
  # waited for it judges the holder as it then stands.
  defp free_slot do
    with {:ok, holders} <-
           Security.list_upgrade_requests_holding_slot(
             actor: Security.upgrades_system(),
             authorize_with: :error
           ) do
      now = Clock.now()
      Enum.reduce_while(holders, :ok, fn holder, :ok -> give_way(holder, now) end)
    end
  end

  # A holder whose time ran out gives the slot up; one still open keeps it.
  defp give_way(holder, now) do
    with true <- UpgradeRequest.timed_out?(holder, now),
         {:ok, _expired} <-
           Security.expire_upgrade_request(holder, actor: Security.upgrades_system()) do
      {:cont, :ok}
    else
      false -> {:halt, {:error, UpgradeRequestRefused.exception(reason: :already_open)}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  # The `:one_open` index refused the insert: another request took the slot
  # between this one's look and its insert.
  defp already_open(_changeset, {:error, error} = result) do
    if slot_taken?(error),
      do: {:error, UpgradeRequestRefused.exception(reason: :already_open)},
      else: result
  end

  defp already_open(_changeset, result), do: result

  defp slot_taken?(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.any?(&match?(%Ash.Error.Changes.InvalidAttribute{field: :open_slot}, &1))
  end
end
