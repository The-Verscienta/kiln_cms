defmodule KilnCMS.CMS.Changes.NormalizeAdminAllowlist do
  @moduledoc """
  One stored spelling per entry of a `KilnCMS.CMS.SiteAdminAllowlist` (#2248):
  `KilnCMS.Security.Changes.NormalizeCidrs` on `:cidrs`, capped at
  `SiteAdminAllowlist.max_entries/0`. Its errors are on `:cidrs`, with the
  fixed English messages `KilnCMSWeb.AdminAllowlistLive` matches to
  translated ones.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.SiteAdminAllowlist
  alias KilnCMS.Security.Changes.NormalizeCidrs

  @impl true
  def change(changeset, _opts, context) do
    NormalizeCidrs.change(
      changeset,
      [attribute: :cidrs, max: SiteAdminAllowlist.max_entries()],
      context
    )
  end
end
