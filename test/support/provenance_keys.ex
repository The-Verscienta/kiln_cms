defmodule KilnCMS.Test.ProvenanceKeys do
  @moduledoc """
  Provenance keys and manifests for tests (#3829). `sign/2` makes a manifest with
  `KilnCMS.Keys.Signing` directly rather than `KilnCMS.Provenance.manifest_for/2`,
  so a test can sign with any keys, or say something false.
  """
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias KilnCMS.Keys.Signing
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.Canonical
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.Signer
  alias KilnCMS.Provenance.SigningKey
  alias KilnCMS.Provenance.StoredKeys

  @doc """
  Turn provenance on with a fresh mounted RSA key, and put the config back
  afterwards. Global state: the test module must be `async: false`.
  """
  def configure!(extra \\ []) do
    prev = Application.get_env(:kiln_cms, Provenance)
    {:ok, rsa} = Signing.generate(:rsa)
    var = "KILN_TEST_PROV_KEYS_#{System.unique_integer([:positive])}"
    System.put_env(var, Signing.private_to_pem(rsa))

    Application.put_env(
      :kiln_cms,
      Provenance,
      Keyword.merge([enabled: true, signing_key: {:env, %{"var" => var}}], extra)
    )

    Provenance.forget_stored_key()

    on_exit(fn ->
      Application.put_env(:kiln_cms, Provenance, prev || [])
      System.delete_env(var)
      Provenance.forget_stored_key()
    end)

    rsa
  end

  def configure_keys!(changes) do
    config = Application.get_env(:kiln_cms, Provenance, [])
    Application.put_env(:kiln_cms, Provenance, Keyword.merge(config, changes))
  end

  @doc "Whether a manifest needs both signatures."
  def require_both!(both?), do: configure_keys!(require_both_signatures: both?)

  @doc "A well-formed ML-DSA-65 public key nobody holds the private half of."
  def public_only, do: {:mldsa65, :crypto.strong_rand_bytes(1952)}

  def key_id(%{public: public}), do: key_id(public)
  def key_id(public), do: public |> Signing.spki_b64() |> KeyRegistry.key_id()

  @doc "Store `public` as Kiln would, with `overrides` on top."
  def store!(public, overrides \\ %{}) do
    Ash.Seed.seed!(
      SigningKey,
      Map.merge(
        %{
          alg: Signing.alg(public),
          key_id: key_id(public),
          public_key_pem: Signing.public_to_pem(public),
          sealed_public_key: StoredKeys.seal(public)
        },
        overrides
      )
    )
  end

  @doc "Store `key` as Kiln would, private half included."
  def store_pair!(%Signing.PrivateKey{} = key, overrides \\ %{}) do
    encrypted = key |> Signing.private_to_pem() |> Vault.seal()
    store!(key.public, Map.merge(%{private_key_encrypted: encrypted}, overrides))
  end

  @doc """
  Store the generated RSA key as releases up to 1.18.1 did: encrypted under the
  vault's shared key, with nothing sealed.
  """
  def unseal_rsa_key! do
    %{sealed_private_key: sealed} =
      KilnCMS.Firing.get_provenance_settings!(authorize?: false)

    {:ok, pem} = Vault.unseal(sealed)

    {1, _} =
      KilnCMS.Repo.update_all("provenance_settings",
        set: [sealed_private_key: nil, private_key_encrypted: Vault.encrypt(pem)]
      )

    Provenance.forget_stored_key()
  end

  @doc "Mount a file holding `pem` as the ML-DSA-65 key. Returns its path."
  def mount_ml_dsa!(pem) do
    path = Path.join(System.tmp_dir!(), "kiln-mldsa-#{System.unique_integer([:positive])}.pem")
    File.write!(path, pem)
    on_exit(fn -> File.rm(path) end)
    configure_keys!(ml_dsa_signing_key: {:file, %{"path" => path}})
    path
  end

  @doc """
  Have `MlDsaKey` take this runtime for one with or without ML-DSA-65. With
  `true` its states can be tested anywhere; making or using a key still needs
  the real thing (`:ml_dsa`).
  """
  def ml_dsa_supported!(supported?) do
    prev = Application.get_env(:kiln_cms, MlDsaKey)
    Application.put_env(:kiln_cms, MlDsaKey, supported?: supported?)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:kiln_cms, MlDsaKey, prev),
        else: Application.delete_env(:kiln_cms, MlDsaKey)
    end)
  end

  @doc """
  Make the stored ML-DSA-65 keys unreadable, for the rest of the test. DDL in
  the sandbox's transaction, rolled back with it.
  """
  def lose_signing_keys_table! do
    KilnCMS.Repo.query!(
      "ALTER TABLE provenance_signing_keys RENAME TO provenance_signing_keys_gone"
    )
  end

  @doc """
  `Provenance.verify/2` as 1.18.1 has it, frozen: what a node of a release before
  `signed_with`, or a consumer who wrote their own, makes of a manifest.
  """
  def verify_as_1_18_1(%{"signature" => %{"value" => signature} = signed} = manifest, body) do
    unsigned = Map.delete(manifest, "signature")
    expected_hash = get_in(manifest, ["artifact", "hash", "value"])
    unaltered = expected_hash == Canonical.digest(body)

    with {:ok, authentic} <-
           Signer.verify(Canonical.encode(unsigned), signature, signed["key_id"]) do
      {:ok,
       %{
         "verified" => unaltered and authentic,
         "unaltered" => unaltered,
         "authentic" => authentic,
         "key_id" => signed["key_id"],
         "claim" => manifest["claim"]
       }}
    end
  end

  def verify_as_1_18_1(_manifest, _body), do: {:error, :malformed_manifest}

  def unsigned(body) do
    %{
      "kiln_provenance" => "1.0",
      "artifact" => %{
        "type" => "page",
        "slug" => "trusted",
        "surface" => "json",
        "hash" => %{"alg" => "sha-256", "value" => Canonical.digest(body)}
      },
      "claim" => %{"signer" => "Kiln Editorial"}
    }
  end

  @doc "A manifest over `body` signed by each key, the RSA one first."
  def sign([rsa | additional] = keys, body) do
    unsigned =
      body
      |> unsigned()
      |> Map.put("signed_with", Enum.map(keys, &Map.take(entry(&1, ""), ["alg", "key_id"])))

    payload = Canonical.encode(unsigned)

    signature =
      case Enum.map(additional, &entry(&1, payload)) do
        [] -> entry(rsa, payload)
        entries -> Map.put(entry(rsa, payload), "additional", entries)
      end

    Map.put(unsigned, "signature", signature)
  end

  @doc "A manifest as every release before `signed_with` made it."
  def sign_rsa_only(rsa, body) do
    unsigned = unsigned(body)
    Map.put(unsigned, "signature", entry(rsa, Canonical.encode(unsigned)))
  end

  @doc "One signature entry. A key with only a public half gets a false signature."
  def entry(%Signing.PrivateKey{} = key, payload) do
    {:ok, signature} = Signing.sign(key, payload)
    %{"alg" => Signing.alg(key), "key_id" => key_id(key), "value" => Base.encode64(signature)}
  end

  def entry({:mldsa65, _key} = public, _payload) do
    %{
      "alg" => Signing.alg(public),
      "key_id" => key_id(public),
      "value" => Base.encode64(:crypto.strong_rand_bytes(3309))
    }
  end
end
