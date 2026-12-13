defmodule KilnCMS.Accounts.Errors.PlatformAdminTarget do
  @moduledoc """
  `User.:reset_second_factor` refused because the account is a platform admin
  (#3844): a standing one (`role: :admin`) or one holding a live temporary
  platform grant (`KilnCMS.Accounts.RoleGrant`), read on the locked row.

  Resetting a platform admin's second factor from the console would let one
  admin session (stolen, or left open) open another admin account to whoever
  knows its password. That reset is done on the server instead, with
  `KilnCMS.Release.reset_second_factor/2` through `bin/kiln_cms rpc`: shell
  access to the host is the gate, and every platform admin is told.

  `:invalid`-class, on `:id`. Nothing was written, no session ended and no one
  was mailed.
  """
  use Splode.Error, fields: [:field], class: :invalid

  @impl true
  def message(_error) do
    "this account is a platform admin — reset its two-step sign-in on the server with " <>
      "bin/kiln_cms rpc 'KilnCMS.Release.reset_second_factor(\"<email>\")', which tells " <>
      "every platform admin"
  end
end
