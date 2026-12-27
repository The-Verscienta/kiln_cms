defmodule KilnCMS.Provenance.StoredKeys do
  @moduledoc """
  The public halves in `KilnCMS.Provenance.SigningKey`, checked before anything
  trusts them (#3829). `KilnCMS.Provenance.KeyRegistry` is the caller.

  A row counts only when its PEM and algorithm are the ones in its sealed copy
  (`seal/1`), which takes `SECRET_KEY_BASE` to write, and its `key_id` is that
  key's. One that doesn't is logged once per node and left out, so the key is
  never published and what it signed is `unknown_key`. That includes a row
  `SECRET_KEY_BASE` no longer opens.

  Private halves are neither read nor decrypted here.
  `KilnCMS.Provenance.MlDsaKey` does that for the key that signs, on top of
  `check/1`.
  """
  require Logger

  alias KilnCMS.Keys.Signing
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Provenance.KeyRegistry

  @columns [:id, :alg, :key_id, :public_key_pem, :sealed_public_key, :status]
  @logged {__MODULE__, :ignored_rows_logged}

  # Says what was sealed, so nothing else the vault holds opens as one of these.
  # The 0xFF keeps it apart from text, which is valid UTF-8 and never has one.
  @seal_prefix <<0xFF, "kiln provenance signing key v1", 0>>

  @type key :: %{public: Signing.public(), status: :active | :retired}

  @doc "The sealed copy of a public key and its algorithm, for `sealed_public_key`."
  @spec seal(Signing.public()) :: binary()
  def seal(public), do: public |> sealed_form() |> Vault.encrypt()

  @doc """
  Every stored key that passes its check, the active one first.

  An error means the rows could not be read: no table yet (a release whose
  migration has not run), or no database.
  """
  @spec load() :: {:ok, [key()]} | {:error, :unavailable}
  def load do
    # authorize?: false — verification has no actor of its own, as with
    # `KilnCMS.Provenance.stored_key/0`. Only public halves are selected.
    case KilnCMS.Firing.list_provenance_signing_keys(
           authorize?: false,
           query: [select: @columns, sort: [status: :asc, inserted_at: :desc]]
         ) do
      {:ok, rows} -> {:ok, Enum.flat_map(rows, &checked/1)}
      {:error, _reason} -> {:error, :unavailable}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :unavailable}
  end

  @doc false
  # Re-arms the warning, with `KilnCMS.Provenance.forget_stored_key/0`.
  def forget_logged, do: :persistent_term.erase(@logged)

  defp checked(row) do
    case check(row) do
      {:ok, public} ->
        [%{public: public, status: row.status}]

      {:error, reason} ->
        warn_once(row, reason)
        []
    end
  end

  @doc """
  The public key in `row`, if it is the one Kiln sealed with it.
  `:undecryptable` when the sealed copy doesn't open, `:mismatch` when it says
  something else.
  """
  @spec check(KilnCMS.Provenance.SigningKey.t()) ::
          {:ok, Signing.public()} | {:error, :undecryptable | :mismatch}
  def check(row) do
    with {:ok, {:mldsa65, _key} = public} <- Signing.public_from_pem(row.public_key_pem),
         {:ok, sealed} <- Vault.decrypt(row.sealed_public_key),
         true <- sealed == sealed_form(public),
         true <- row.alg == Signing.alg(public),
         true <- row.key_id == KeyRegistry.key_id(Signing.spki_b64(public)) do
      {:ok, public}
    else
      {:error, :decrypt_failed} -> {:error, :undecryptable}
      _differs -> {:error, :mismatch}
    end
  end

  defp sealed_form(public),
    do: @seal_prefix <> Signing.alg(public) <> <<0>> <> Base.decode64!(Signing.spki_b64(public))

  # Each verification reads the rows again, so without this a bad row would log
  # once per request.
  defp warn_once(row, reason) do
    logged = :persistent_term.get(@logged, MapSet.new())

    unless MapSet.member?(logged, {row.id, reason}) do
      :persistent_term.put(@logged, MapSet.put(logged, {row.id, reason}))

      Logger.warning(
        "Provenance: ignoring the signing key in provenance_signing_keys row #{row.id}: " <>
          describe(reason)
      )
    end
  end

  defp describe(:undecryptable),
    do:
      "its sealed copy does not open with SECRET_KEY_BASE. If that was rotated, set " <>
        "PREVIOUS_SECRET_KEY_BASE to the old secret and run mix kiln.vault.reencrypt. " <>
        "Otherwise the row was not written by this instance."

  defp describe(:mismatch),
    do:
      "its public key, algorithm or key id is not the one Kiln sealed with it, so the row " <>
        "was changed outside Kiln."
end
