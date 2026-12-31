defmodule KilnCMS.Mail.Settings.Changes.TrustDkim do
  @moduledoc """
  Seals the row's key and its source when the `key_id` argument is the key's id, worked
  out from the private key itself (`KilnCMS.Mail.KeySource`). The selector stays, so the
  published DNS record does too. Judged on the row as locked: declare it after
  `get_and_lock_for_update()`.
  """
  use Ash.Resource.Change

  alias KilnCMS.Keys
  alias KilnCMS.Mail.KeySource
  alias KilnCMS.Provenance.KeyRegistry

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn %{data: row} = changeset ->
      named = KeyRegistry.normalize_key_id(Ash.Changeset.get_argument(changeset, :key_id))

      with {:ok, %{key_id: key_id, pem: pem}} <- KeySource.identify(row),
           {:named, {:ok, ^key_id}} <- {:named, named},
           {:ok, attributes} <-
             KeySource.confirmed(row.dkim_key_provider, row.dkim_key_provider_config, pem) do
        Ash.Changeset.force_change_attributes(changeset, attributes)
      else
        {:named, _another} -> refuse(changeset, "is not the id of the mail signing key")
        {:error, reason} -> refuse(changeset, "can't be checked: #{Keys.describe_error(reason)}")
      end
    end)
  end

  defp refuse(changeset, message),
    do: Ash.Changeset.add_error(changeset, field: :key_id, message: message)
end
