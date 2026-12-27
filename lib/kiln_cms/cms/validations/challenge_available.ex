defmodule KilnCMS.CMS.Validations.ChallengeAvailable do
  @moduledoc """
  Refuses switching a form's human verification on (`Form.challenge`
  `:always`, #2249) while no form on its site can ask for one: no usable
  provider, the kill switch on, the operator's `CHALLENGE_FORMS=false`, or the
  site's own settings turning it off or being unusable (#2505,
  `KilnCMS.Challenge.SiteSettings`).

  Saving it anyway would leave a form the admin believes is protected and a
  page that draws nothing. The setting is clamped on every read regardless
  (`KilnCMS.Challenge.form_required?/2`), so this is about telling the admin
  the truth at the moment they ask, not about enforcement.

  Only when the changeset is *changing* `challenge`: a form switched on while
  it was available can still be renamed or deactivated after the operator
  turns forms off, the same rule `KilnCMS.CMS.Validations.EmbedCeiling`
  follows for a stale allowlist.
  """
  use Ash.Resource.Validation

  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.SiteSettings

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def validate(changeset, _opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :challenge) and
         Ash.Changeset.get_attribute(changeset, :challenge) == :always and
         not Challenge.forms_available?(SiteSettings.for_org(org_id(changeset))) do
      {:error,
       Ash.Error.Changes.InvalidAttribute.exception(
         field: :challenge,
         message:
           "can't be turned on: human verification isn't available for this site's forms. " <>
             "A site admin can set it up on the Human verification page, unless the operator " <>
             "has turned it off."
       )}
    else
      :ok
    end
  end

  # The tenant of the write, or the stored form's site.
  defp org_id(%{tenant: nil, data: data}), do: Map.get(data, :org_id)
  defp org_id(%{tenant: tenant}), do: KilnCMS.Accounts.org_id(tenant)

  @impl true
  def describe(_opts),
    do: [message: "can't be turned on while human verification is unavailable", vars: []]
end
