defmodule KilnCMS.Provenance.Verdict do
  @moduledoc """
  What a manifest's signatures add up to (#3829).
  `KilnCMS.Provenance.verify/2` and `verdict/1` are this module's callers.

  ## The two shapes

  A manifest names one RSA signature in `signature`. It may also name, in the
  signed top-level field `signed_with`, every signature it was made with, and
  carry the others in `signature.additional`:

      "signed_with": [{"alg": "rsa-sha256", "key_id": "sha256:…"},
                      {"alg": "ml-dsa-65", "key_id": "sha256:…"}],
      "signature": {"alg": "rsa-sha256", "key_id": "sha256:…", "value": "…",
                    "additional": [{"alg": "ml-dsa-65", "key_id": "sha256:…", "value": "…"}]}

  `signature` is not itself signed, so without `signed_with` a stripped
  signature would leave no trace. Kiln has written it since it could sign with
  ML-DSA-65, also when it signs with RSA alone. A manifest with neither field is
  an older one and rests on RSA alone.

  ## The verdict

  Every signature is checked, and then the worst thing found decides:

    1. `:tampered`: the body's hash differs; a signature fails against a key we
       hold; or the signatures are not the ones `signed_with` names. Input of
       the wrong shape is `{:error, :malformed_manifest}`, which `verdict/1`
       reports as tampered too.
    2. `:verified`: a valid ML-DSA-65 signature beside an RSA one that is valid
       or whose key is revoked; or, unless both signatures are required, a valid
       RSA one when no ML-DSA-65 signature is named or this runtime can't check
       it.
    3. `:unverifiable`: anything else. A valid signature beside one by a key we
       don't hold, can't look up or (for ML-DSA-65) no longer trust is here, not
       above.

  Revoking an RSA key is the operator's own statement, and the way on when RSA
  is broken, so the manifests it signed then rest on ML-DSA-65 alone. A key id
  we have never held states nothing: anyone can write one, so it doesn't let the
  ML-DSA-65 key vouch by itself.

  An algorithm this release doesn't know is `"not_checked"` when `signed_with`
  names it, and never decides, so a later release can add one.

  ## Requiring both

  Someone who can forge RSA can leave the ML-DSA-65 signature out, naming RSA
  only or nothing, and that is `:verified` as every older manifest is. With
  `:require_both_signatures` on
  (`KilnCMS.Provenance.require_both_signatures?/0`), RSA alone no longer counts:

    * no ML-DSA-65 signature named: `:unverifiable`, `:signature_required`, with
      a `"not_signed"` outcome for it;
    * one this runtime can't check: `:unverifiable`, `:signature_not_checked`.

  Not `:tampered`: an older manifest looks like this, and so does one made while
  there was no ML-DSA-65 key.
  """

  alias KilnCMS.Keys.Signing
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.Canonical
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.Signer

  @rsa "rsa-sha256"
  @ml_dsa "ml-dsa-65"

  @tampered ~w(invalid missing unexpected key_mismatch)

  @typedoc """
  One signature's outcome, `%{"alg", "key_id", "result"}`. The result is
  `"valid"`; `"invalid"` (fails against a key we hold); `"missing"` (named in
  `signed_with`, not there); `"unexpected"` (there, not named);
  `"key_mismatch"` (there, under another key id); `"unknown_key"`;
  `"revoked_key"`; `"key_unavailable"` (the stored keys can't be read just now);
  `"not_checked"`; or `"not_signed"` (there is no ML-DSA-65 signature and one is
  required; its `"key_id"` is nil).
  """
  @type signature :: %{String.t() => String.t() | nil}

  @type outcome ::
          {:ok, :verified | :tampered, map()} | {:error, term(), [signature()]}

  @doc """
  Judge `manifest` against `body`.

  `{:ok, status, result}` when there is a verdict, `result` being what
  `KilnCMS.Provenance.verify/2` returns. `{:error, reason, signatures}` when
  there is none, `reason` naming the first key at fault, a revoked one before
  an unknown one; with no key at fault `:keys_unavailable`, and then
  `:signature_required` or `:signature_not_checked`. Never raises on a manifest
  decoded from JSON.
  """
  @spec evaluate(term(), map()) :: outcome()
  def evaluate(%{"signature" => %{} = signature} = manifest, body) do
    if Map.has_key?(manifest, "signed_with") or Map.has_key?(signature, "additional"),
      do: KeyRegistry.with_cache(fn -> all_signatures(manifest, signature, body) end),
      else: rsa_alone(manifest, signature, body)
  end

  def evaluate(_manifest, _body), do: malformed()

  ## No `signed_with`: RSA only

  defp rsa_alone(manifest, %{"value" => value} = signature, body) when is_binary(value),
    do: rsa_alone(manifest, value, signature["key_id"], body)

  defp rsa_alone(_manifest, _signature, _body), do: malformed()

  # No key id is the key that signs today, as it always was.
  defp rsa_alone(manifest, value, key_id, body) when is_nil(key_id) or is_binary(key_id) do
    case Signer.verify(payload(manifest), value, key_id) do
      {:ok, authentic} ->
        result = if authentic, do: "valid", else: "invalid"
        settle(manifest, body, [outcome(@rsa, key_id, result)])

      {:error, reason} ->
        {:error, reason, [outcome(@rsa, key_id, unresolved(reason))]}
    end
  end

  defp rsa_alone(_manifest, _value, _key_id, _body), do: malformed()

  ## `signed_with`: every signature it names, and no other

  defp all_signatures(manifest, signature, body) do
    with {:ok, named} <- named(manifest["signed_with"]),
         {:ok, present} <- present(signature) do
      payload = payload(manifest)

      settle(
        manifest,
        body,
        Enum.map(named, &check(&1, present, payload)) ++ unexpected(present, named)
      )
    else
      :error -> malformed()
    end
  end

  defp settle(manifest, body, signatures) do
    both? = Provenance.require_both_signatures?()
    signatures = if both?, do: name_absent(signatures), else: signatures

    case rank(signatures, both?) do
      :verified -> conclude(manifest, body, true, signatures)
      :tampered -> conclude(manifest, body, false, signatures)
      :unverifiable -> unverifiable(manifest, body, signatures)
    end
  end

  # Only where the absence is what decides.
  defp name_absent(signatures) do
    if rank(signatures, false) == :verified and not Enum.any?(signatures, &(&1["alg"] == @ml_dsa)),
      do: signatures ++ [outcome(@ml_dsa, nil, "not_signed")],
      else: signatures
  end

  # An altered body is tampering whoever signed the hash.
  defp unverifiable(manifest, body, signatures) do
    if unaltered?(manifest, body),
      do: {:error, reason(signatures), signatures},
      else: conclude(manifest, body, nil, signatures)
  end

  defp named([_ | _] = entries) do
    with true <-
           Enum.all?(
             entries,
             &match?(%{"alg" => a, "key_id" => k} when is_binary(a) and is_binary(k), &1)
           ),
         algs = Enum.map(entries, & &1["alg"]),
         true <- @rsa in algs and algs == Enum.uniq(algs) do
      {:ok, Enum.map(entries, &{&1["alg"], &1["key_id"]})}
    else
      false -> :error
    end
  end

  defp named(_other), do: :error

  # By algorithm. The outer signature is RSA, which is what every release
  # before `signed_with` takes it for, so nothing else may stand there.
  defp present(%{"alg" => @rsa} = signature) do
    additional = Map.get(signature, "additional", [])

    with true <- is_list(additional),
         entries = [signature | additional],
         true <- Enum.all?(entries, &signature?/1),
         by_alg = Map.new(entries, &{&1["alg"], &1}),
         true <- map_size(by_alg) == length(entries) do
      {:ok, by_alg}
    else
      false -> :error
    end
  end

  defp present(_signature), do: :error

  defp signature?(%{"alg" => alg, "key_id" => key_id} = entry)
       when is_binary(alg) and is_binary(key_id),
       do: alg not in [@rsa, @ml_dsa] or is_binary(entry["value"])

  defp signature?(_other), do: false

  defp check({alg, key_id}, _present, _payload) when alg not in [@rsa, @ml_dsa],
    do: outcome(alg, key_id, "not_checked")

  defp check({alg, key_id}, present, payload) do
    result =
      case present do
        %{^alg => %{"key_id" => ^key_id, "value" => value}} -> verify(alg, key_id, value, payload)
        %{^alg => _another_key} -> "key_mismatch"
        _absent -> "missing"
      end

    outcome(alg, key_id, result)
  end

  defp unexpected(present, named) do
    names = Enum.map(named, &elem(&1, 0))

    for {alg, %{"key_id" => key_id}} <- Enum.sort(present),
        alg not in names,
        do: outcome(alg, key_id, "unexpected")
  end

  defp verify(alg, key_id, value, payload) do
    with {:ok, public} <- KeyRegistry.manifest_verifier(alg, key_id),
         {:ok, raw} <- Base.decode64(value),
         {:ok, true} <- Signing.verify(public, payload, raw) do
      "valid"
    else
      {:error, reason} -> unresolved(reason)
      _wrong_or_not_base64 -> "invalid"
    end
  end

  defp unresolved({:unknown_key_id, _key_id}), do: "unknown_key"
  defp unresolved({:revoked_key_id, _key_id}), do: "revoked_key"
  defp unresolved(:keys_unavailable), do: "key_unavailable"
  defp unresolved(_not_checkable), do: "not_checked"

  ## Ranking

  @doc """
  The verdict a set of signature outcomes gives, the hash aside; `both?` is
  whether both signatures are required. See the moduledoc.
  """
  @spec rank([signature()], boolean()) :: :verified | :tampered | :unverifiable
  def rank(signatures, both?) do
    results = Map.new(signatures, &{&1["alg"], &1["result"]})

    if Enum.any?(signatures, &(&1["result"] in @tampered)),
      do: :tampered,
      else: rank(results[@rsa], results[@ml_dsa], both?)
  end

  defp rank(rsa, "valid", _both?) when rsa in ["valid", "revoked_key"], do: :verified
  defp rank("valid", ml_dsa, false) when ml_dsa in [nil, "not_checked"], do: :verified
  defp rank(_rsa, _ml_dsa, _both?), do: :unverifiable

  @doc """
  Whether sound signatures by these keys would verify here: the RSA key's id,
  then any others', as `KilnCMS.Provenance.manifest_key_ids/1` lists them.
  For counting manifests without checking each one.

  Ids carry no algorithm, so an id after the first is taken for an ML-DSA-65
  key's, the only other kind there is. `both?` is whether both signatures are
  required, and is the setting when left out.
  """
  @spec verifiable?([String.t() | nil], boolean()) :: boolean()
  def verifiable?(key_ids, both? \\ Provenance.require_both_signatures?())

  def verifiable?([rsa | additional], both?) do
    [expected(@rsa, rsa) | Enum.map(additional, &expected(@ml_dsa, &1))]
    |> rank(both?)
    |> Kernel.==(:verified)
  end

  def verifiable?([], _both?), do: false

  defp expected(alg, key_id) when is_binary(key_id) do
    result =
      case KeyRegistry.manifest_verifier(alg, key_id) do
        {:ok, {type, _key}} -> if Signing.can_verify?(type), do: "valid", else: "not_checked"
        {:error, reason} -> unresolved(reason)
      end

    outcome(alg, key_id, result)
  end

  defp expected(alg, key_id), do: outcome(alg, key_id, "unknown_key")

  ## Results

  # `authentic` is nil when the signatures settle nothing and the body does.
  defp conclude(manifest, body, authentic, signatures) do
    unaltered = unaltered?(manifest, body)
    verified = unaltered and authentic == true

    {:ok, if(verified, do: :verified, else: :tampered),
     %{
       "verified" => verified,
       "unaltered" => unaltered,
       "authentic" => authentic,
       "key_id" => manifest["signature"]["key_id"],
       "claim" => manifest["claim"],
       "signatures" => signatures
     }}
  end

  # The last clause is an ML-DSA-65 signature this runtime can't check: anything
  # else ranks as verified or tampered.
  defp reason(signatures) do
    find = fn result -> Enum.find(signatures, &(&1["result"] == result)) end

    cond do
      revoked = find.("revoked_key") -> {:revoked_key_id, revoked["key_id"]}
      unknown = find.("unknown_key") -> {:unknown_key_id, unknown["key_id"]}
      find.("key_unavailable") -> :keys_unavailable
      find.("not_signed") -> :signature_required
      true -> :signature_not_checked
    end
  end

  defp malformed, do: {:error, :malformed_manifest, []}

  defp outcome(alg, key_id, result), do: %{"alg" => alg, "key_id" => key_id, "result" => result}

  defp payload(manifest), do: manifest |> Map.delete("signature") |> Canonical.encode()

  defp unaltered?(%{"artifact" => %{"hash" => %{"value" => value}}}, body),
    do: value == Canonical.digest(body)

  defp unaltered?(_manifest, _body), do: false
end
