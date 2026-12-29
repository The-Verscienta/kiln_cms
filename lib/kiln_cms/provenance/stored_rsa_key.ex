defmodule KilnCMS.Provenance.StoredRsaKey do
  @moduledoc """
  The RSA key in `KilnCMS.Provenance.Settings`, and whether Kiln put it there.

  The private key is sealed (`KilnCMS.Keys.Vault.seal/1`), under a key that only
  signing keys use. What opens in `sealed_private_key` was put there by Kiln.

  ## A key from before that

  Releases up to 1.18.1 kept the key in `private_key_encrypted`, encrypted like
  every other secret. Kiln refuses a key stored like that, and never seals one by
  itself, in a migration or later. An operator who
  has checked the key's id against a copy kept outside the database has it accepted
  with `KilnCMS.Release.trust_provenance_rsa_key/1`, which moves it.
  """
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Provenance.KeyRegistry

  @type row :: %{
          :private_key_encrypted => binary(),
          :sealed_private_key => binary() | nil,
          optional(term()) => term()
        }

  @doc """
  The private key PEM in `row`, if it is sealed. `{:error, :unverified_stored_key}`
  when what the row holds opens and isn't a sealed RSA key, and
  `{:error, :decrypt_failed}` when no configured secret opens any of it.
  """
  @spec open(row()) :: {:ok, binary()} | {:error, :decrypt_failed | :unverified_stored_key}
  def open(row) do
    with {:ok, held_as, pem} <- read(row) do
      if held_as == :sealed and match?({:ok, _public}, public(pem)),
        do: {:ok, pem},
        else: {:error, :unverified_stored_key}
    end
  end

  @doc """
  The key in `row`, sealed or not: its PEM, its public half and its id, worked out
  from the key itself. For showing and sealing it, never for signing.
  """
  @spec identify(row()) ::
          {:ok, %{pem: binary(), public: Signing.public(), key_id: String.t()}}
          | {:error, :decrypt_failed | :unusable}
  def identify(row) do
    with {:ok, _held_as, pem} <- read(row) do
      case public(pem) do
        {:ok, public} -> {:ok, %{pem: pem, public: public, key_id: key_id(public)}}
        :error -> {:error, :unusable}
      end
    end
  end

  @doc "What an operator does about a key that is refused."
  @spec recovery() :: String.t()
  def recovery do
    "See what is stored with KilnCMS.Release.trust_provenance_rsa_key/0, or mount a new key " <>
      "with KILN_PROVENANCE_KEY_FILE and re-fire existing content (docs/provenance.md)."
  end

  defp read(row) do
    with {:sealed, {:error, :decrypt_failed}} <- {:sealed, Vault.unseal(row.sealed_private_key)},
         {:encrypted, {:error, :decrypt_failed}} <-
           {:encrypted, Vault.decrypt(row.private_key_encrypted)} do
      {:error, :decrypt_failed}
    else
      {held_as, {:ok, pem}} -> {:ok, held_as, pem}
    end
  end

  defp public(pem) do
    case Signing.private_from_pem(pem) do
      {:ok, %{type: :rsa, public: public}} -> {:ok, public}
      _other -> :error
    end
  end

  defp key_id(public), do: public |> Signing.spki_b64() |> KeyRegistry.key_id()
end
