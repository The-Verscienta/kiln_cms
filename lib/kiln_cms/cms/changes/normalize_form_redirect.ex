defmodule KilnCMS.CMS.Changes.NormalizeFormRedirect do
  @moduledoc """
  Decides whether a form's new redirect may be saved, and stores it in one form
  (#2264): a full address, on the form's own site or an allowed one, spells its
  origin the way `KilnCMS.Forms.Redirect.origin/1` does. Everything is decided
  by `KilnCMS.Forms.Redirect.for_save/2`.

  In a `before_action`, because it reads the site's list as the system. Ash
  answers an invalid changeset **before** it authorizes the caller, so an
  earlier check would let someone who can't edit forms find out which sites
  are listed. `KilnCMS.CMS.Validations.FormRedirect` runs earlier but reads
  nothing.

  Only when the redirect is changing. A form whose site has been removed from
  the list can still be renamed, and its redirect isn't used until the site is
  listed again. A new form with a redirect, a copy included, is always checked.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.Validations.FormRedirect
  alias KilnCMS.Forms.Redirect

  @impl true
  def change(changeset, _opts, context) do
    if Ash.Changeset.changing_attribute?(changeset, :redirect_url),
      do: Ash.Changeset.before_action(changeset, &decide(&1, context.actor)),
      else: changeset
  end

  # The org id is the stored one on an update, and the tenant's (or the default
  # site's), which Ash has set by now, on a create.
  defp decide(changeset, actor) do
    case Ash.Changeset.get_attribute(changeset, :redirect_url) do
      nil ->
        changeset

      value ->
        opts = [
          org_id: Ash.Changeset.get_attribute(changeset, :org_id),
          slug: Ash.Changeset.get_attribute(changeset, :slug),
          tenant: changeset.tenant,
          actor: actor
        ]

        case Redirect.for_save(value, opts) do
          {:ok, text} ->
            Ash.Changeset.force_change_attribute(changeset, :redirect_url, text)

          {:error, reason} ->
            Ash.Changeset.add_error(changeset, FormRedirect.error(reason))
        end
    end
  end
end
