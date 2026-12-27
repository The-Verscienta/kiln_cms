defmodule KilnCMS.CMS.Validations.ReadbackDocumentType do
  @moduledoc """
  A read-back target names a content type of the site (#3951), by the public
  name its events carry. Anything else would be a target no event ever matches.
  """
  use Ash.Resource.Validation
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.ContentTypes

  @impl true
  def validate(changeset, _opts, _context) do
    type = Ash.Changeset.get_attribute(changeset, :document_type)
    known = changeset |> Scoping.subject_org_id() |> ContentTypes.all_for_org()

    if is_nil(type) or Enum.any?(known, &(to_string(&1.type) == type)),
      do: :ok,
      else:
        {:error,
         InvalidAttribute.exception(
           field: :document_type,
           message: dgettext_noop("errors", "is not a content type of this site")
         )}
  end
end
