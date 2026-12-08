defmodule KilnCMS.CMS.Errors.ReleaseFull do
  @moduledoc """
  An add refused because the release already holds as many pending items as
  `KilnCMS.CMS.Releases.max_items/0` allows
  (`KilnCMS.CMS.Validations.ReleaseWithinSizeLimit`).

  Its own type rather than an `Ash.Error.Changes.InvalidChanges` on
  `:release_id`, which the other release checks also return ("not found",
  "no longer open", "size could not be checked"). A caller adding many records
  at once tells this refusal apart by its struct, never by its message text,
  and can stop there: every later add to the same release would be refused
  the same way (#3299).
  """
  use Splode.Error, fields: [:cap], class: :invalid
  use Gettext, backend: KilnCMSWeb.Gettext

  @impl true
  def message(%{cap: cap}),
    do: gettext("release is full (%{cap} items); ship or split it", cap: cap)
end
