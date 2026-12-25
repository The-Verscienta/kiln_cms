defmodule KilnCMS.Provenance.Signer do
  @moduledoc """
  RSA signing/verification for provenance manifests (#340) and everything
  governance signs. RSA only: a manifest's ML-DSA-65 signature is checked by
  `KilnCMS.Provenance.Verdict`.

  Reuses the DKIM signing infrastructure (`KilnCMS.Keys`): the same RSA key
  handling that signs outbound mail signs content manifests. The key source is
  config (`KilnCMS.Provenance.signing_key`, resolved by `KilnCMS.Keys.fetch(:provenance)`),
  so an operator can either reuse the DKIM key (`:dkim`) or point at a dedicated
  content-signing key.

  Signatures are RSASSA-PKCS1-v1_5 over SHA-256 — deterministic, so re-deriving
  a manifest for the same immutable artifact yields the same signature.

  Signing always uses the *active* key; verification resolves the key named by
  the signature's `key_id` through `KilnCMS.Provenance.KeyRegistry`, so a
  rotation doesn't invalidate what was signed before it.
  """

  alias KilnCMS.Keys
  alias KilnCMS.Provenance.KeyRegistry

  @doc """
  Sign a canonical payload binary. Returns `{:ok, base64_signature}` or an
  error describing why the key couldn't be resolved.

  A revoked active key (`KeyRegistry.revoked/0`) refuses with
  `{:error, {:revoked_key_id, id}}` before anything is signed.
  """
  @spec sign(binary()) :: {:ok, String.t()} | {:error, term()}
  def sign(payload) when is_binary(payload) do
    with {:ok, pem} <- Keys.fetch(:provenance),
         {:ok, private_key} <- Keys.rsa_private_key(pem),
         :ok <- KeyRegistry.check_revoked(own_key_id(private_key)) do
      signature = :public_key.sign(payload, :sha256, private_key)
      {:ok, Base.encode64(signature)}
    end
  end

  @doc """
  Verify a base64 signature over `payload` using the key named by `key_id`.

  `nil` (the default) means the active signing key. A `key_id` naming a
  rotated-out key resolves through the retired registry, so historical
  signatures keep verifying across rotations.

  `{:ok, false}` is a signature that failed against a key we **do** hold —
  evidence of tampering. `{:error, {:unknown_key_id, _}}` is a key we don't
  hold at all, which says nothing either way; callers must not conflate them.
  """
  @spec verify(binary(), String.t(), String.t() | nil) :: {:ok, boolean()} | {:error, term()}
  def verify(payload, base64_signature, key_id \\ nil)

  def verify(payload, base64_signature, key_id) when is_binary(payload) do
    with {:ok, signature} <- decode_b64(base64_signature),
         {:ok, public_key} <- KeyRegistry.verifier(key_id) do
      {:ok, :public_key.verify(payload, :sha256, signature, public_key)}
    end
  end

  @doc """
  The public key material consumers need to verify manifests offline.

  Returns `{:ok, %{alg, key_id, public_key_pem, public_key_b64, keys,
  additional_keys, revoked}}`.
  The top-level fields describe the **active** key; `keys` lists every key that
  can still verify something we published — the active one plus each
  registered retired key — so a consumer holding a manifest signed before a
  rotation looks its `signature.key_id` up here instead of failing.

  `additional_keys` lists the ML-DSA-65 keys the same way, for the signatures a
  manifest carries beside its RSA one (#3829). Apart from `keys`, because a
  consumer that loads each of those as an RSA key would fail on one. Left out,
  not empty, when the stored keys can't be read: an empty list would tell a
  consumer to drop a key it already has.

  `revoked` lists the ids of revoked keys (ids only), so a consumer that cached
  one of them learns to stop trusting it. A revoked key is in neither list, and
  a revoked active key is `{:error, {:revoked_key_id, id}}`.
  """
  @spec public_key_info() :: {:ok, map()} | {:error, term()}
  def public_key_info, do: KeyRegistry.with_cache(&read_public_key_info/0)

  defp read_public_key_info do
    with {:ok, current} <- KeyRegistry.current() do
      {:ok,
       %{
         "alg" => "rsa-sha256",
         "key_id" => current.key_id,
         "public_key_pem" => current.pem,
         "public_key_b64" => current.der_b64,
         "keys" => [
           describe(current, "rsa-sha256", "active")
           | Enum.map(KeyRegistry.retired(), &describe(&1, "rsa-sha256", "retired"))
         ],
         "revoked" => KeyRegistry.revoked() |> MapSet.to_list() |> Enum.sort()
       }
       |> Map.merge(additional_keys())}
    end
  end

  @doc "Stable fingerprint of the active signing key: `sha256:<hex>` over the SPKI DER."
  @spec key_id() :: {:ok, String.t()} | {:error, term()}
  def key_id do
    with {:ok, current} <- KeyRegistry.current(), do: {:ok, current.key_id}
  end

  defp own_key_id(private_key),
    do:
      private_key
      |> Keys.rsa_public_key()
      |> Keys.rsa_public_key_der_b64()
      |> KeyRegistry.key_id()

  defp additional_keys do
    case KeyRegistry.read_additional() do
      {:ok, keys} ->
        %{"additional_keys" => Enum.map(keys, &describe(&1, &1.alg, Atom.to_string(&1.status)))}

      {:incomplete, _keys} ->
        %{}
    end
  end

  defp describe(entry, alg, status) do
    %{
      "key_id" => entry.key_id,
      "alg" => alg,
      "status" => status,
      "public_key_pem" => entry.pem,
      "public_key_b64" => entry.der_b64
    }
  end

  defp decode_b64(str) do
    case Base.decode64(str) do
      {:ok, bin} -> {:ok, bin}
      :error -> {:error, :invalid_signature_encoding}
    end
  end
end
