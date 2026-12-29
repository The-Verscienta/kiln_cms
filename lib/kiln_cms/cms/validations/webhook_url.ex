defmodule KilnCMS.CMS.Validations.WebhookUrl do
  @moduledoc """
  A webhook endpoint's URL: one Kiln may connect to
  (`KilnCMS.Webhooks.SafeUrl.validate/1`) and, when it is being set or
  changed, one an HTTP client would send
  (`KilnCMS.Webhooks.SafeUrl.validate_target/1`).

  The second only for a new URL: an endpoint saved before the rule can still be
  switched on or off, or given other events. Its deliveries fail with the
  client's refusal, as they did.
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Webhooks.SafeUrl

  @impl true
  def validate(changeset, _opts, _context) do
    url = Ash.Changeset.get_attribute(changeset, :url)

    with true <- is_binary(url),
         :ok <- SafeUrl.validate(url),
         :ok <- validate_target(changeset, url) do
      :ok
    else
      false ->
        :ok

      {:error, message} ->
        # No `value:` (#2245): the error is logged and reported, and the
        # URL may be the credential.
        {:error, InvalidAttribute.exception(field: :url, message: message)}
    end
  end

  defp validate_target(changeset, url) do
    if Ash.Changeset.changing_attribute?(changeset, :url),
      do: SafeUrl.validate_target(url),
      else: :ok
  end
end
