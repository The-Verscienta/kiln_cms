defmodule KilnCMS.Provenance.Settings.Changes.TrustKey do
  @moduledoc """
  Seals the stored RSA key when the `key_id` argument is its id, worked out from
  the private key itself, and empties the column an earlier release kept it in
  (`KilnCMS.Provenance.StoredRsaKey`). The two columns in the clear are set from
  the key too. Judged on the row as locked: declare it after
  `get_and_lock_for_update()`.
  """
  use Ash.Resource.Change

  alias KilnCMS.Keys.Signing
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.StoredRsaKey

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn %{data: row} = changeset ->
      named = KeyRegistry.normalize_key_id(Ash.Changeset.get_argument(changeset, :key_id))

      case StoredRsaKey.identify(row) do
        {:ok, %{key_id: key_id, public: public, pem: pem}} when named == {:ok, key_id} ->
          changeset
          |> Ash.Changeset.force_change_attribute(:sealed_private_key, Vault.seal(pem))
          |> Ash.Changeset.force_change_attribute(:private_key_encrypted, <<>>)
          |> Ash.Changeset.force_change_attribute(:public_key_pem, Signing.public_to_pem(public))
          |> Ash.Changeset.force_change_attribute(:key_id, key_id)

        {:ok, _another} ->
          refuse(changeset, "is not the id of the stored key")

        {:error, :decrypt_failed} ->
          refuse(changeset, "can't be checked: SECRET_KEY_BASE does not open the stored key")

        {:error, :unusable} ->
          refuse(changeset, "can't be checked: what is stored is not an RSA key")
      end
    end)
  end

  defp refuse(changeset, message),
    do: Ash.Changeset.add_error(changeset, field: :key_id, message: message)
end
