defmodule KilnCMS.CMS.Changes.NormalizeRedirectOrigins do
  @moduledoc """
  One stored spelling per entry of a `KilnCMS.CMS.SiteFormRedirects` list
  (#2264): `KilnCMS.Forms.Redirect.origin/1`, which is also how an address's
  origin is spelled when the two are compared.

  An entry that isn't an exact origin is left as it was typed, so that
  `KilnCMS.CMS.Validations.RedirectOrigins` can name it. Duplicates are left
  for it too.
  """
  use Ash.Resource.Change

  alias KilnCMS.Forms.Redirect

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :redirect_origins) do
      {:ok, origins} when is_list(origins) ->
        Ash.Changeset.force_change_attribute(
          changeset,
          :redirect_origins,
          Enum.map(origins, &normalize/1)
        )

      _unchanged_or_nil ->
        changeset
    end
  end

  defp normalize(entry) do
    case Redirect.origin(entry) do
      {:ok, origin} -> origin
      :error -> entry
    end
  end
end
