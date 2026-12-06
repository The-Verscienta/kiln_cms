defmodule KilnCMS.Accounts.Errors.RestoreHeld do
  @moduledoc """
  A write or a mail refused because the account is held after a restore
  (`KilnCMS.Accounts.RestoreHold`): a new password, a confirmation, a
  takeover, a reset link or an invitation's accept, before a platform admin
  approved the account (`User.:approve_restore_hold`).

  `:invalid`-class, on the field that names the account. The sign-in doors do
  not raise it: they fail as for an unknown account, so a held account cannot
  be told apart from one that does not exist. Only a caller who already knows
  the account (the accounts console, an invitation's accept) is told.
  """
  use Splode.Error, fields: [:field], class: :invalid

  @impl true
  def message(_error),
    do: "is held after a restore: an administrator must approve the account first"
end
