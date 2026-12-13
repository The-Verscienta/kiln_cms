defmodule KilnCMS.Accounts.Errors.NothingToReset do
  @moduledoc """
  `User.:reset_second_factor` (#2536) refused because the account holds no
  second factor: no authenticator app, no recovery codes and no passkey, read
  on the locked row. Nothing was written, no session ended and no one was
  mailed. The console says so as information, not as a failure.

  `:invalid`-class, on `:id`.
  """
  use Splode.Error, fields: [:field], class: :invalid

  @impl true
  def message(_error), do: "this account has no second factor to reset"
end
