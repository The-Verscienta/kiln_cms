defmodule KilnCMS.Accounts.Changes.RequeueExpiredRegistration do
  @moduledoc """
  Puts a registration the site's expiry turned away back in the queue once
  the applicant has confirmed their address (#2515), on
  `OrgMembership.:requeue_expired_registration`.

  In a `before_action` hook declared after `Changes.LockAccount` and
  `get_and_lock_for_update()`, so it judges the row as it is now, locked for
  the rest of the transaction, and not the struct the caller holds: an
  approval committed meanwhile is seen, and the re-queue refused, so it can
  never put an approved row back to waiting. It refuses
  (`RegistrationRefused`):

    * `:not_expired` — the row is not `:rejected` with `expired_at` set: still
      waiting, approved, or rejected by an admin. An admin's rejection is
      never undone here, only by an admin approving the row;
    * `:erased` — the applicant's account was erased;
    * `:unconfirmed` — the applicant has still not confirmed their address,
      which is what the expiry turned them away for.

  Otherwise the row is written back to `:pending` with `expired_at` and
  `decided_at` cleared. Forced, as `Changes.DecideRegistration` does, because
  the change body runs against the caller's struct.

  The applicant's account is read `authorize?: false`: the actor may be the
  system, and the read only decides whether to refuse.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.RegistrationRefused

  @impl true
  def change(changeset, _opts, _context),
    do: Ash.Changeset.before_action(changeset, &requeue/1)

  @impl true
  def atomic(_changeset, _opts, _context),
    do: {:not_atomic, "judges the row as locked before writing it"}

  defp requeue(%{data: %{status: :rejected, expired_at: %DateTime{}} = row} = changeset) do
    with :confirmed <- applicant_state(row.user_id),
         :open <- site_state(row.organization_id) do
      Ash.Changeset.force_change_attributes(changeset, %{
        status: :pending,
        expired_at: nil,
        decided_at: nil
      })
    else
      refused -> refuse(changeset, refused)
    end
  end

  defp requeue(changeset), do: refuse(changeset, :not_expired)

  # A site that closed registration since takes nobody back on its waiting
  # list; an unreadable setting refuses too, and the row stays rejected.
  defp site_state(org_id) do
    case Accounts.RegistrationPolicy.closed(org_id) do
      {:ok, false} -> :open
      {:ok, true} -> :closed
      {:error, :unavailable} -> :settings_unavailable
    end
  end

  defp applicant_state(user_id) do
    # authorize?: false — reads the applicant's confirmation as stored; only refuses
    case Accounts.get_user(user_id, authorize?: false, not_found_error?: false) do
      {:ok, %{anonymized_at: %DateTime{}}} -> :erased
      {:ok, %{confirmed_at: %DateTime{}}} -> :confirmed
      _other -> :unconfirmed
    end
  end

  defp refuse(changeset, reason),
    do:
      Ash.Changeset.add_error(
        changeset,
        RegistrationRefused.exception(field: :status, reason: reason)
      )
end
