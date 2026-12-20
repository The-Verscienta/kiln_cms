defmodule KilnCMS.CMS.Validations.ReadbackTargetInRequestOrg do
  @moduledoc """
  A read-back target and its endpoint both belong to the request's site
  (#3951), for the reason `KilnCMS.CMS.Validations.WebhookEndpointInRequestOrg`
  gives: the admin check judges the org the request is in and never looks at
  the row's, and in a fail-open build a tenant-less read crosses orgs. The
  database would not refuse a foreign `endpoint_id` either; the reference is by
  id alone.

  On a create it also refuses an endpoint that is not in Kiln's own format: a
  Slack endpoint hears about no content, so nothing would ever be checked.
  """
  use Ash.Resource.Validation
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.{InvalidAttribute, InvalidChanges}
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS

  @impl true
  def validate(changeset, _opts, context) do
    org_id = Scoping.subject_org_id(changeset)

    case changeset.data do
      %{org_id: ^org_id} when is_binary(org_id) ->
        :ok

      %{org_id: other} when is_binary(other) ->
        # Names neither org: the caller is not entitled to learn where it lives.
        {:error,
         InvalidChanges.exception(
           message: dgettext_noop("errors", "is not a read-back target of this site")
         )}

      _new ->
        endpoint(changeset, org_id, context.actor)
    end
  end

  # As the person saving it, so the endpoint must be one they may see.
  defp endpoint(changeset, org_id, actor) do
    id = Ash.Changeset.get_attribute(changeset, :endpoint_id)

    case CMS.get_webhook_endpoint(id, actor: actor, tenant: org_id) do
      {:ok, %{format: :kiln}} ->
        :ok

      {:ok, _other_format} ->
        refuse(dgettext_noop("errors", "must send Kiln's own webhook format"))

      {:error, _not_found_or_refused} ->
        refuse(dgettext_noop("errors", "is not a webhook endpoint of this site"))
    end
  end

  defp refuse(message),
    do: {:error, InvalidAttribute.exception(field: :endpoint_id, message: message)}
end
