defmodule KilnCMS.Accounts.Errors.NotRestoreHeld do
  @moduledoc """
  `User.:approve_restore_hold` refused because the account is not held after
  a restore (`KilnCMS.Accounts.RestoreHold`): never held, or already approved.
  Decided on the locked row, so a second click on the button, or two admins
  approving at once, cannot replace a password the owner has set since.

  `:invalid`-class, on the field that names the account.
  """
  use Splode.Error, fields: [:field], class: :invalid

  @impl true
  def message(_error), do: "is not held after a restore, so there is nothing to approve"
end
