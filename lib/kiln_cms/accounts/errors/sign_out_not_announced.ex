defmodule KilnCMS.Accounts.Errors.SignOutNotAnnounced do
  @moduledoc """
  "Sign out everyone on every site" rolled back because the platform notice
  telling every platform admin about it could not be written (#3487,
  `KilnCMS.Security.AlertGate.insert_platform_notice!/1`). Nothing was
  revoked and nothing was recorded. Its own type, so the page can say why
  rather than "try again".
  """
  use Splode.Error, fields: [], class: :unknown

  @impl true
  def message(_error), do: "the sign-out could not be announced to the platform admins"
end
