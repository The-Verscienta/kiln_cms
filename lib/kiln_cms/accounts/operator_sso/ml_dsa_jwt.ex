defmodule KilnCMS.Accounts.OperatorSso.MlDsaJwt do
  @moduledoc """
  Verifies an ID token signed with ML-DSA-65 (RFC 9964), for Assent (#4002).

  `KilnCMS.Accounts.OperatorSso.Strategy` attaches it only when ML-DSA-65 is
  what the operator's provider must use, so every other algorithm is an error
  here. The key is the provider's JWK: `kty` "AKP", `alg` "ML-DSA-65", and a
  `pub` of exactly 1952 bytes. One that also carries `priv`, or that is marked
  for something other than verifying signatures, is refused.

  Nothing a provider sends makes `verify/3` raise. Assent hides an adapter's
  reason from its error, so each refusal is logged here as a fixed sentence,
  with nothing from the token or the key in it.

  Assent checks the claims (`iss`, `aud`, `exp`, `nonce`), not this module.
  """

  @behaviour Assent.JWTAdapter

  require Logger

  @alg "ML-DSA-65"
  @public_key_bytes 1952
  @signature_bytes 3309

  @reasons %{
    token_format: "the token is not three dot-separated parts",
    header_encoding: "the token header is not a base64url-encoded JSON object",
    header_alg: "the token header's alg is not ML-DSA-65",
    header_crit: "the token header has a crit parameter",
    payload_encoding: "the token payload is not a base64url-encoded JSON object",
    signature_encoding: "the signature is not base64url",
    signature_length: "the signature is not #{@signature_bytes} bytes",
    signature_mismatch: "the signature does not match",
    jwk_format: "the JWK is not a JSON object",
    jwk_kty: "JWK kty is not AKP",
    jwk_alg: "JWK alg is not ML-DSA-65",
    jwk_private: "the JWK contains a private key",
    jwk_use: "JWK use is not sig",
    jwk_key_ops: "JWK key_ops does not include verify",
    jwk_pub_encoding: "JWK pub is missing or not base64url",
    jwk_pub_length: "JWK pub is not #{@public_key_bytes} bytes",
    crypto: "this runtime could not run the ML-DSA-65 check"
  }

  # Only the `client_secret_jwt` and `private_key_jwt` client authentication
  # methods sign, with the client's own key and algorithm: Assent's default
  # adapter does that as it would without this one.
  @impl true
  defdelegate sign(claims, alg, secret_or_private_key, opts), to: Assent.JWTAdapter.AssentJWT

  @impl true
  def verify(token, jwk, opts) do
    with {:ok, {header_part, payload_part, signature_part}} <- split(token),
         {:ok, header} <- decode_object(header_part, opts, :header_encoding),
         :ok <- check_header(header),
         {:ok, claims} <- decode_object(payload_part, opts, :payload_encoding),
         {:ok, signature} <- decode_base64url(signature_part, :signature_encoding),
         {:ok, verified?} <-
           verify_signature(header_part <> "." <> payload_part, signature, jwk) do
      unless verified?, do: log(:signature_mismatch)
      {:ok, %{header: header, claims: claims, signature: signature, verified?: verified?}}
    else
      {:error, reason} ->
        log(reason)
        {:error, reason}
    end
  end

  @doc """
  Whether `signature` is `jwk`'s ML-DSA-65 signature over `signing_input` (a
  JWS's first two parts, still encoded, with the dot between them). An error
  when the key or the signature is not one ML-DSA-65 could use.
  """
  @spec verify_signature(binary(), binary(), term()) :: {:ok, boolean()} | {:error, atom()}
  def verify_signature(signing_input, signature, jwk) do
    with {:ok, public_key} <- public_key(jwk),
         :ok <- check_length(signature, @signature_bytes, :signature_length) do
      crypto_verify(signing_input, signature, public_key)
    end
  end

  # `:crypto` raises rather than answers when it lacks the algorithm or rejects
  # the key. The boot check and the length checks rule out the causes known
  # today; whatever is left must refuse the sign-in, not crash the request.
  defp crypto_verify(signing_input, signature, public_key) do
    {:ok, :crypto.verify(:mldsa65, :none, signing_input, signature, public_key)}
  rescue
    _error in [ErlangError, ArgumentError] -> {:error, :crypto}
  end

  defp split(token) when is_binary(token) do
    case String.split(token, ".") do
      [header, payload, signature] -> {:ok, {header, payload, signature}}
      _other -> {:error, :token_format}
    end
  end

  defp split(_token), do: {:error, :token_format}

  defp decode_object(part, opts, reason) do
    with {:ok, json} <- decode_base64url(part, reason),
         {:ok, %{} = object} <- Assent.json_library(opts).decode(json) do
      {:ok, object}
    else
      _other -> {:error, reason}
    end
  end

  defp decode_base64url(value, reason) when is_binary(value) do
    case Base.url_decode64(value, padding: false) do
      {:ok, decoded} -> {:ok, decoded}
      :error -> {:error, reason}
    end
  end

  defp decode_base64url(_value, reason), do: {:error, reason}

  # `crit` names extensions a verifier must understand (RFC 7515, section
  # 4.1.11), and this one understands none.
  defp check_header(%{"crit" => _names}), do: {:error, :header_crit}
  defp check_header(%{"alg" => @alg}), do: :ok
  defp check_header(_header), do: {:error, :header_alg}

  defp public_key(%{} = jwk) do
    with :ok <- check(jwk["kty"] == "AKP", :jwk_kty),
         :ok <- check(jwk["alg"] == @alg, :jwk_alg),
         :ok <- check(not Map.has_key?(jwk, "priv"), :jwk_private),
         :ok <- check(Map.get(jwk, "use", "sig") == "sig", :jwk_use),
         :ok <- check(verify_op?(jwk), :jwk_key_ops),
         {:ok, public_key} <- decode_base64url(jwk["pub"], :jwk_pub_encoding),
         :ok <- check_length(public_key, @public_key_bytes, :jwk_pub_length) do
      {:ok, public_key}
    end
  end

  defp public_key(_jwk), do: {:error, :jwk_format}

  defp verify_op?(%{"key_ops" => ops}), do: is_list(ops) and "verify" in ops
  defp verify_op?(_jwk), do: true

  defp check_length(value, bytes, reason),
    do: check(is_binary(value) and byte_size(value) == bytes, reason)

  defp check(true, _reason), do: :ok
  defp check(false, reason), do: {:error, reason}

  defp log(reason),
    do: Logger.warning("Operator SSO refused an ID token: #{Map.fetch!(@reasons, reason)}.")
end
