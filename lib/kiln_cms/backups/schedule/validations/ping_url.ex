defmodule KilnCMS.Backups.Schedule.Validations.PingUrl do
  @moduledoc """
  A schedule's `ping_url` (#2229) is checked as a webhook URL is, when it is
  set or changed (owner decision, 2026-11-17): `KilnCMS.Webhooks.SafeUrl`
  refuses anything but `http(s)` (`https` only in production), a missing
  host, `localhost`, `.local`, `.internal` and the metadata names, and a host
  that is or resolves to a private, loopback, link-local or otherwise
  reserved address. User info (`user:pass@`) is refused too: the URL is
  shown masked, and a password in it would be a credential the mask drops
  without saying so. Ports are not restricted.

  There is no list of private hosts that opens one (unlike
  `BACKUP_S3_PRIVATE_HOSTS`, ADR 0069): an operator with an internal check
  keeps it on cron's `BACKUP_PING_URL`. Saving is not the only check:
  `KilnCMS.Backups.PingWorker` checks and pins the address again on every
  request (`KilnCMS.SafeFetch`).

  The error carries no `value:` (ADR 0028), as the webhook URL validation:
  the URL may be the credential.
  """
  use Ash.Resource.Validation
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Webhooks.SafeUrl

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def validate(changeset, _opts, _context) do
    with true <- Ash.Changeset.changing_attribute?(changeset, :ping_url),
         url when is_binary(url) <- Ash.Changeset.get_attribute(changeset, :ping_url),
         :ok <- no_userinfo(url),
         :ok <- SafeUrl.validate(url) do
      :ok
    else
      {:error, message} ->
        {:error, InvalidAttribute.exception(field: :ping_url, message: message)}

      _unchanged_or_cleared ->
        :ok
    end
  end

  defp no_userinfo(url) do
    case URI.parse(url) do
      %URI{userinfo: info} when is_binary(info) -> {:error, userinfo_message()}
      _no_userinfo -> :ok
    end
  end

  # Translated where the form shows it (`translate_error/1`).
  defp userinfo_message,
    do: dgettext_noop("errors", "must not include a user name or password")
end
