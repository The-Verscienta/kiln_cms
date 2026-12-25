defmodule KilnCMS.Provenance.SigningKey.Changes.GenerateKey do
  @moduledoc """
  Fills a new `KilnCMS.Provenance.SigningKey` row with a fresh ML-DSA-65 key:
  the private PEM sealed, the public half in the clear and sealed, and its
  `key_id`. An error on a runtime without ML-DSA-65.

  In a before-action hook, which runs once the caller is authorized: a refused
  one makes no key, and is refused the same way on every runtime.
  """
  use Ash.Resource.Change

  alias KilnCMS.Keys
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.StoredKeys

  @impl true
  def change(changeset, _opts, _context),
    do: Ash.Changeset.before_action(changeset, &put_key/1)

  defp put_key(changeset) do
    case Signing.generate(:mldsa65) do
      {:ok, %{public: public} = key} ->
        Ash.Changeset.force_change_attributes(changeset, %{
          alg: Signing.alg(key),
          key_id: KeyRegistry.key_id(Signing.spki_b64(public)),
          private_key_encrypted: key |> Signing.private_to_pem() |> Vault.encrypt(),
          public_key_pem: Signing.public_to_pem(public),
          sealed_public_key: StoredKeys.seal(public)
        })

      {:error, reason} ->
        Ash.Changeset.add_error(changeset, field: :alg, message: Keys.describe_error(reason))
    end
  end
end
