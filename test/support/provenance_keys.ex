defmodule KilnCMS.Test.ProvenanceKeys do
  @moduledoc """
  Provenance keys and dual-signed manifests for tests (#3829), made with
  `KilnCMS.Keys.Signing` directly: nothing in the app signs one yet.
  """
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias KilnCMS.Keys.Signing
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.Canonical
  alias KilnCMS.Provenance.KeyRegistry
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
