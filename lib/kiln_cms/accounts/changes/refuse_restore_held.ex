defmodule KilnCMS.Accounts.Changes.RefuseRestoreHeld do
  @moduledoc """
  Refuses an update of an account held after a restore
  (`KilnCMS.Accounts.RestoreHold`), on the `User` updates that could put a
  new credential on it: a password change or reset, an invitation's accept,
  a magic-link or SSO takeover, a confirmation, and two-step enrolment.

  The hold is the sentinel in `hashed_password`, so any write of that column
  would lift it without an approval. Declared resource-wide on `User`, with
  the `where:` naming those actions; only `:approve_restore_hold` and an
  erasure (`:anonymize`) may write a held row's password, and the drift test
  in `test/kiln_cms/accounts/restore_hold_doors_test.exs` fails when an
  action that can write it is in neither list.

  Decided on the row as it stands under `FOR KEY SHARE`
  (`KilnCMS.Accounts.AccountLock.share_state/1`), in the write's own
  transaction, never on the struct the request loaded: a struct read before
  the restore carries the old hash. Declared after `Changes.LockAccount`, so
  an erased account is refused as erased first.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.AccountLock
  alias KilnCMS.Accounts.Errors.RestoreHeld

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case AccountLock.share_state(changeset.data.id) do
        {:ok, %{held?: true}} ->
          Ash.Changeset.add_error(changeset, RestoreHeld.exception(field: :id))

        _not_held_or_missing ->
          changeset
      end
    end)
  end

  # Ash asks every atomic update on `User` for this change's atomic form
  # before the `where:` rules it out; the hook runs in the transaction either
  # way.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
