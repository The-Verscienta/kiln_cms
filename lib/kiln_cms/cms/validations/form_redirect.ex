defmodule KilnCMS.CMS.Validations.FormRedirect do
  @moduledoc """
  Refuses a form redirect that no site's list could make acceptable (#2264):
  one `KilnCMS.Forms.Redirect` can't read as a safe path or address, or the
  form's own address. It reads nothing, so it can answer before the save is
  authorized. `KilnCMS.CMS.Changes.NormalizeFormRedirect` decides the rest.

  Only when the redirect is changing, like that change.

  Each error's `vars` carry its `reason`
  (`t:KilnCMS.Forms.Redirect.reason/0`). The console shows a translated
  message for it (`KilnCMSWeb.FormRedirectMessages`).
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Forms.Redirect

  @impl true
  def validate(changeset, _opts, _context) do
    with true <- Ash.Changeset.changing_attribute?(changeset, :redirect_url),
         value when is_binary(value) <- Ash.Changeset.get_attribute(changeset, :redirect_url),
         {:error, reason} <-
           Redirect.check_text(value, Ash.Changeset.get_attribute(changeset, :slug)) do
      {:error, error(reason)}
    else
      _unchanged_cleared_or_allowed -> :ok
    end
  end

  @impl true
  def describe(_opts), do: [message: "must be a safe redirect", vars: []]

  @doc "The error for a refused redirect."
  @spec error(Redirect.reason()) :: Exception.t()
  def error(reason) do
    InvalidAttribute.exception(
      field: :redirect_url,
      message: message(reason),
      vars: [reason: reason]
    )
  end

  defp message(:invalid),
    do: "must be a path that starts with one /, or a full https:// address"

  defp message(:https_required), do: "must use https://"
  defp message(:own_form), do: "can't be this form's own address"

  defp message(:origin_not_allowed),
    do: "must be on this site, or on a site listed in this site's form settings"

  defp message(:origins_unavailable),
    do: "can't be checked: this site's list of allowed redirect sites couldn't be read"
end
