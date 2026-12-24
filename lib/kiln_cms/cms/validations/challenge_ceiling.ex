defmodule KilnCMS.CMS.Validations.ChallengeCeiling do
  @moduledoc """
  Holds a site's own human-verification settings (`SiteChallengeSettings`,
  #2505) to what the operator allows:

    * while the operator has the check off for forms (`CHALLENGE_FORMS=false`, or
      the kill switch), a provider, site key or secret cannot be set or changed.
      Turning the check off for the site, and clearing or removing its keys, always
      can: a site may lower the ceiling, never raise it (`docs/decisions/0018-*`);
    * the provider must be one a site may pick
      (`KilnCMS.Challenge.site_providers/0`).

  Only what the save is *changing* is held to either, so a row whose provider
  has since gone, or one from before the operator turned forms off, can still be
  switched off. The settings are clamped on every read regardless
  (`KilnCMS.Challenge.SiteSettings`), so this is about telling the admin when
  they ask.
  """
  use Ash.Resource.Validation

  alias Ash.Changeset
  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Challenge

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def validate(changeset, _opts, _context) do
    provider = Changeset.get_attribute(changeset, :provider)

    cond do
      is_nil(provider) ->
        :ok

      not Challenge.forms_allowed?() and changing_keys?(changeset) ->
        refuse(
          "can't be set: the operator has turned human verification off for forms on this " <>
            "deployment"
        )

      Changeset.changing_attribute?(changeset, :provider) and
          not List.keymember?(Challenge.site_providers(), provider, 0) ->
        refuse("isn't a provider this deployment offers")

      true ->
        :ok
    end
  end

  @impl true
  def describe(_opts), do: [message: "must be allowed by the operator", vars: []]

  defp changing_keys?(changeset) do
    Changeset.changing_attribute?(changeset, :provider) or
      Changeset.changing_attribute?(changeset, :site_key) or
      Changeset.get_argument(changeset, :secret_key) not in [nil, ""]
  end

  defp refuse(message),
    do: {:error, InvalidAttribute.exception(field: :provider, message: message)}
end
