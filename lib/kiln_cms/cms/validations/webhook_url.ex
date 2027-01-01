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
  alias KilnCMS.CMS.Changes.StoreWebhookUrl
  alias KilnCMS.Webhooks.SafeUrl

  @impl true
  def validate(changeset, _opts, _context) do
    url = url(changeset)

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

  # Another URL than deliveries go to now. The same one sent along again is not
  # being set.
  defp new?(%{action_type: :create}, _url), do: true
  defp new?(changeset, url), do: url != KilnCMS.CMS.WebhookEndpoint.url(changeset.data)

  # The one submitted, else the one deliveries go to. Submitted, not changed
  # (#2794): `KilnCMS.CMS.Changes.StoreWebhookUrl` also writes one that equals
  # the record in hand. `nil` is a URL that can't be read, or no valid one, which
  # that change or Ash's cast refuses; the endpoint may still be switched off.
  defp url(changeset) do
    cond do
      StoreWebhookUrl.submitted?(changeset) ->
        case StoreWebhookUrl.submitted_url(changeset) do
          {:ok, url} -> url
          :error -> nil
        end

      changeset.action_type == :create ->
        nil

      true ->
        KilnCMS.CMS.WebhookEndpoint.url(changeset.data)
    end
  end

  defp validate_target(changeset, url) do
    if new?(changeset, url),
      do: SafeUrl.validate_target(url),
      else: :ok
  end
end
