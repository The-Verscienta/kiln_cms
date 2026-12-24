defmodule KilnCMS.CMS.Changes.KeepRegistrationClosed do
  @moduledoc """
  A `KilnCMS.CMS.SiteRegistration` `:save` that does not name
  `registration_closed` leaves it as stored.

  `:save` is an upsert, and every column with a default arrives as that
  default when the caller leaves it out (`KilnCMS.CMS.SiteCompliance` says
  why). For this one switch the default is the open direction: a script that
  saved `%{approval_required: true}` on a closed site would open it without
  saying so. So when the input does not carry the field, the stored value is
  read and written back. A site with no row has nothing to keep. A stored
  value that cannot be read refuses the save, since "open" is what it would
  otherwise write.

  Creates only: an `:update` changes what it names and nothing else.
  """
  use Ash.Resource.Change

  @field :registration_closed

  @impl true
  def change(%{action_type: :create} = changeset, _opts, _context) do
    if named?(changeset.params),
      do: changeset,
      else: Ash.Changeset.before_action(changeset, &keep/1)
  end

  def change(changeset, _opts, _context), do: changeset

  @impl true
  def atomic(changeset, _opts, _context), do: {:ok, changeset}

  defp named?(params) when is_map(params),
    do: Map.has_key?(params, @field) or Map.has_key?(params, Atom.to_string(@field))

  defp named?(_params), do: false

  defp keep(changeset) do
    case KilnCMS.CMS.list_site_registration(
           tenant: changeset.tenant,
           actor: KilnCMS.OrgSettings.system(:registrations),
           authorize_with: :error
         ) do
      {:ok, [%{registration_closed: stored}]} ->
        Ash.Changeset.force_change_attribute(changeset, @field, stored)

      {:ok, []} ->
        changeset

      _unreadable ->
        Ash.Changeset.add_error(changeset,
          field: @field,
          message: "could not be read, so it must be named in this save"
        )
    end
  end
end
