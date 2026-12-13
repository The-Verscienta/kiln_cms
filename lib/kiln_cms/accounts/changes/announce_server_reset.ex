defmodule KilnCMS.Accounts.Changes.AnnounceServerReset do
  @moduledoc """
  Tells every platform admin that an account's two-step sign-in was reset on
  the server (#3844), on `User.:reset_second_factor_from_server`.

  The reset is the operator's, at a shell on the host
  (`KilnCMS.Release.reset_second_factor/2`), and it is the only way to reset
  a platform admin's second factor. Someone who got a shell could use it to
  open an admin account to whoever knows its password, so the platform admins
  hear of every one: a platform notice, `second_factor_reset_from_server`
  with the account's `user_id`
  (`KilnCMS.Security.AlertGate.insert_platform_notice!/1`), which every
  platform admin is sent by email and in the bell, the account's owner
  included when they are one (`KilnCMS.Security.Changes.DeliverAlert`). The
  owner also gets the reset's own mail (`Changes.NotifyFactorRemoved`).

  In the transaction, in an `after_action`, and it fails closed like
  `KilnCMS.Accounts.SignOutEveryone`'s notice: a notice that cannot be written
  rolls the reset back, so nothing is cleared, recorded or mailed without it.
  An unknown change name is a bug here, not a failed write, and raises.
  """
  use Ash.Resource.Change

  require Logger

  alias KilnCMS.Security.AlertGate

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, user -> announce(user) end)
  end

  defp announce(user) do
    AlertGate.insert_platform_notice!(%{
      change: "second_factor_reset_from_server",
      user_id: user.id
    })

    {:ok, user}
  rescue
    error in ArgumentError ->
      reraise error, __STACKTRACE__

    error ->
      Logger.error(
        "Two-step sign-in reset on the server rolled back: the platform notice could not " <>
          "be written: " <> Exception.message(error)
      )

      {:error,
       Ash.Error.Changes.InvalidChanges.exception(
         fields: [:id],
         message: "the platform admins could not be told, so nothing was reset"
       )}
  end
end
