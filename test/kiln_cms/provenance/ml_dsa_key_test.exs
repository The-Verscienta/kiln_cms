defmodule KilnCMS.Provenance.MlDsaKeyTest do
  @moduledoc """
  Which ML-DSA-65 key signs (#3829): every state it can be in, what is published
  with a mounted one, and generating one.
  """
  # async: false: the provenance config, SECRET_KEY_BASE and the log latch are
  # VM-global.
  use KilnCMS.DataCase, async: false
  @moduletag :capture_log

  import KilnCMS.Test.ProvenanceKeys

  alias KilnCMS.Keys
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.Signer
  alias KilnCMS.Provenance.SigningKey
  alias KilnCMS.Provenance.StoredKeys
  alias KilnCMS.Repo
  alias KilnCMS.Test.SecretKeyBaseRotation

  setup do
    configure!()
    ml_dsa_supported!(true)
    :ok
  end

  defp ml_dsa_key do
    {:ok, key} = Signing.generate(:mldsa65)
    key
  end

  defp published, do: Enum.map(KeyRegistry.additional(), &{&1.key_id, &1.status})

  # The statuses that never sign, and that no key may be generated for.
  defp assert_no_key(problem) do
    assert MlDsaKey.fetch() == {:error, problem}
    assert MlDsaKey.status() == problem
    assert is_binary(MlDsaKey.describe(problem))
  end

  describe "the stored key" do
    test "none is :missing" do
      assert_no_key(:missing)
      # A retired one is not a key to sign with.
      store!(public_only(), %{status: :retired})
      assert_no_key(:missing)
    end

    @tag :ml_dsa
    test "signs under its own id" do
      key = ml_dsa_key()
      store_pair!(key)

      assert {:ok, %{key_id: id, private_key: private_key}} = MlDsaKey.fetch()
      assert MlDsaKey.status() == :available
      assert id == key_id(key)
      {:ok, signature} = Signing.sign(private_key, "payload")
      {:ok, public} = KeyRegistry.manifest_verifier("ml-dsa-65", id)
      assert {:ok, true} = Signing.verify(public, "payload", signature)
    end

    test "with no private half is :rejected" do
      store!(public_only())
      assert_no_key(:rejected)
    end

    test "with something else for a private half is :rejected" do
      {:ok, rsa} = Signing.generate(:rsa)

      for pem <- ["not a key", Signing.private_to_pem(rsa)] do
        store!(public_only(), %{private_key_encrypted: Vault.seal(pem)})
        assert_no_key(:rejected)
        Repo.delete_all(SigningKey)
      end
    end

    @tag :ml_dsa
    test "with another key's private half is :rejected, though both are Kiln's" do
      other = ml_dsa_key() |> Signing.private_to_pem() |> Vault.seal()
      store_pair!(ml_dsa_key(), %{private_key_encrypted: other})
      assert_no_key(:rejected)
    end

    @tag :ml_dsa
    test "with another key's seal is :rejected, whatever its private half" do
      store_pair!(ml_dsa_key(), %{sealed_public_key: StoredKeys.seal(public_only())})
      assert_no_key(:rejected)
    end

    test "with a public half that isn't the sealed one is :rejected" do
      store!(public_only(), %{sealed_public_key: StoredKeys.seal(public_only())})
      assert_no_key(:rejected)
    end

    test "with a seal or a private half that doesn't open is :undecryptable" do
      store!(public_only(), %{sealed_public_key: "whatever"})
      assert_no_key(:undecryptable)
      Repo.delete_all(SigningKey)

      store!(public_only(), %{private_key_encrypted: "whatever"})
      assert_no_key(:undecryptable)
    end

    @tag :ml_dsa
    test "has a private half that opens only as a seal" do
      row = store_pair!(ml_dsa_key())
      assert MlDsaKey.status() == :available
      assert Vault.decrypt(row.private_key_encrypted) == {:error, :decrypt_failed}
    end

    @tag :ml_dsa
    test "with the RSA row's sealed key for a private half is :rejected" do
      {:ok, rsa} = Signing.generate(:rsa)
      sealed = rsa |> Signing.private_to_pem() |> Vault.seal()
      store_pair!(ml_dsa_key(), %{private_key_encrypted: sealed})
      assert_no_key(:rejected)
    end

    @tag :ml_dsa
    test "under another SECRET_KEY_BASE is :undecryptable, and opens with the old one back" do
      store_pair!(ml_dsa_key())
      old = SecretKeyBaseRotation.rotate_to(SecretKeyBaseRotation.new_secret(), previous: [])
      assert_no_key(:undecryptable)
      assert MlDsaKey.describe(:undecryptable) =~ "PREVIOUS_SECRET_KEY_BASE"

      Application.put_env(:kiln_cms, Vault, previous_secret_key_bases: [old])
      assert MlDsaKey.status() == :available
    end

    test "that can't be read is :unavailable, not :missing" do
      lose_signing_keys_table!()
      assert_no_key(:unavailable)
    end

    @tag :ml_dsa
    test "revoked is said so, inside a scope that resolved it too" do
      key = ml_dsa_key()
      store_pair!(key)
      id = key_id(key)

      KeyRegistry.with_cache(fn ->
        assert {:ok, _key} = MlDsaKey.fetch()
        configure_keys!(revoked_key_ids: [id])
        assert_no_key({:revoked, id})
      end)

      assert [{"provenance_ml_dsa_key_revoked", message}] = MlDsaKey.boot_report()
      assert message =~ id
      assert message =~ "KILN_PROVENANCE_ML_DSA_KEY_FILE"
      # The registry knows the id, and the RSA key is not the revoked one.
      assert KeyRegistry.revocation_report() == []
    end
  end

  describe "the mounted key" do
    @tag :ml_dsa
    test "wins, and turns the stored one retired" do
      [stored, mounted] = [ml_dsa_key(), ml_dsa_key()]
      store_pair!(stored)
      assert published() == [{key_id(stored), :active}]

      mount_ml_dsa!(Signing.private_to_pem(mounted))
      assert {:ok, %{key_id: id}} = MlDsaKey.fetch()
      assert id == key_id(mounted)
      assert published() == [{key_id(mounted), :active}, {key_id(stored), :retired}]
      assert MlDsaKey.boot_report() == []

      {:ok, info} = Signer.public_key_info()
      assert Enum.map(info["additional_keys"], & &1["status"]) == ["active", "retired"]
    end

    @tag :ml_dsa
    test "is published once when it is the stored key, or registered as retired" do
      key = ml_dsa_key()
      store_pair!(key)
      mount_ml_dsa!(Signing.private_to_pem(key))
      configure_keys!(retired_keys: [Signing.public_to_pem(key.public)])
      assert published() == [{key_id(key), :active}]
    end

    @tag :ml_dsa
    test "revoked does not fall back to the stored one" do
      [stored, mounted] = [ml_dsa_key(), ml_dsa_key()]
      store_pair!(stored)
      mount_ml_dsa!(Signing.private_to_pem(mounted))
      id = key_id(mounted)
      configure_keys!(revoked_key_ids: [id])

      assert_no_key({:revoked, id})
      assert published() == [{key_id(stored), :retired}]
      assert [{"provenance_ml_dsa_key_revoked", _message}] = MlDsaKey.boot_report()
      assert KeyRegistry.revocation_report() == []
    end

    test "that can't be used does not fall back, and is reported" do
      stored = store!(public_only())
      {:ok, rsa} = Signing.generate(:rsa)
      missing = {:file, %{"path" => "/nonexistent/ml-dsa.pem"}}

      assert_unreadable = fn expected ->
        assert {:error, {:unreadable, _reason} = problem} = MlDsaKey.fetch()
        assert_no_key(problem)
        assert published() == [{stored.key_id, :retired}]

        assert [{"provenance_ml_dsa_key_unreadable", message}] = MlDsaKey.boot_report()
        assert message =~ "KILN_PROVENANCE_ML_DSA_KEY_FILE"
        assert message =~ expected
        refute message =~ "BEGIN"
      end

      configure_keys!(ml_dsa_signing_key: missing)
      assert_unreadable.("cannot read /nonexistent/ml-dsa.pem")

      for pem <- [
            "not a key",
            Signing.private_to_pem(rsa),
            Signing.public_to_pem(public_only())
          ] do
        mount_ml_dsa!(pem)
        assert_unreadable.("not an ML-DSA-65 private key")
      end

      configure_keys!(ml_dsa_signing_key: {:env, %{"var" => "KILN_TEST_UNSET_ML_DSA"}})
      assert_unreadable.("KILN_TEST_UNSET_ML_DSA")

      # A PEM where a source belongs is not repeated, in a message or a status.
      configure_keys!(ml_dsa_signing_key: Signing.private_to_pem(rsa))
      assert_unreadable.("the configured key source is not a")
      refute inspect(MlDsaKey.status()) =~ "BEGIN"
    end

    # Not "unknown": it may be the key that can't be read.
    test "that can't be read leaves an id we don't know unjudged" do
      stored = store!(public_only())
      stray = key_id(public_only())

      assert {:error, {:unknown_key_id, ^stray}} =
               KeyRegistry.manifest_verifier("ml-dsa-65", stray)

      configure_keys!(ml_dsa_signing_key: {:file, %{"path" => "/nonexistent/ml-dsa.pem"}})
      assert {:error, :keys_unavailable} = KeyRegistry.manifest_verifier("ml-dsa-65", stray)
      assert {:ok, _public} = KeyRegistry.manifest_verifier("ml-dsa-65", stored.key_id)

      # And it may be the one that was revoked.
      configure_keys!(revoked_key_ids: [stray])
      assert [{"provenance_revoked_key_unmatched", message}] = KeyRegistry.revocation_report()
      assert message =~ "Not every ML-DSA-65 key could be read"
    end

    # A list without it would tell a consumer to drop a key it already has.
    test "that can't be read leaves the published list out, not short" do
      store!(public_only())
      assert {:ok, %{"additional_keys" => [_stored]}} = Signer.public_key_info()

      configure_keys!(ml_dsa_signing_key: {:file, %{"path" => "/nonexistent/ml-dsa.pem"}})
      assert {:ok, info} = Signer.public_key_info()
      refute Map.has_key?(info, "additional_keys")
      refute Map.has_key?(Signer.trust_info(), "additional_keys")
    end

    test "on a runtime that can't use it leaves its signatures not checked, not in doubt" do
      rsa = configure!()
      mount_ml_dsa!("whatever it holds")
      ml_dsa_supported!(false)
      body = %{"title" => "Trusted"}
      # Signed elsewhere, with the mounted key.
      manifest = sign([rsa, public_only()], body)

      assert {:verified, %{"signatures" => [_rsa, %{"result" => "not_checked"}]}} =
               Provenance.verdict(%{manifest: manifest, body: body})

      require_both!(true)

      assert {:unverifiable, %{"reason" => "signature_not_checked"}} =
               Provenance.verdict(%{manifest: manifest, body: body})
    end

    test "counts as a mounted key, for the staging scrub's warning" do
      configure_keys!(signing_key: nil)
      refute Keys.provenance_key_mounted?()
      store!(public_only())
      refute Keys.provenance_key_mounted?()
      configure_keys!(ml_dsa_signing_key: {:file, %{"path" => "/nonexistent/ml-dsa.pem"}})
      refute Keys.provenance_key_mounted?()
      mount_ml_dsa!("whatever it holds")
      assert Keys.provenance_key_mounted?()
    end
  end

  test "a runtime without ML-DSA-65 is :unsupported, and says so only if a key is mounted" do
    ml_dsa_supported!(false)
    assert_no_key(:unsupported)
    store!(public_only())
    assert_no_key(:unsupported)
    assert MlDsaKey.boot_report() == []

    mount_ml_dsa!("whatever it holds")
    assert_no_key(:unsupported)
    assert [{"provenance_ml_dsa_key_unsupported", message}] = MlDsaKey.boot_report()
    assert message =~ "OTP 29.2"
  end

  describe "in a with_cache scope" do
    test "a failure is kept, and forgotten after it" do
      KeyRegistry.with_cache(fn ->
        assert MlDsaKey.status() == :missing
        store!(public_only())
        assert MlDsaKey.status() == :missing
      end)

      assert MlDsaKey.status() == :rejected
    end

    @tag :ml_dsa
    test "a key is resolved once, whatever becomes of the file" do
      key = ml_dsa_key()
      path = mount_ml_dsa!(Signing.private_to_pem(key))

      KeyRegistry.with_cache(fn ->
        assert {:ok, resolved} = MlDsaKey.fetch()
        File.rm!(path)
        assert {:ok, ^resolved} = MlDsaKey.fetch()
        assert published() == [{key_id(key), :active}]
        refute inspect(Process.get()) =~ inspect(key.secret)
      end)

      assert {:unreadable, _reason} = MlDsaKey.status()
    end
  end

  describe "generate/1" do
    @tag :ml_dsa
    test "two callers that both saw none end with one key" do
      assert MlDsaKey.status() == :missing
      # Inside a scope that remembers :missing, too.
      KeyRegistry.with_cache(fn ->
        assert MlDsaKey.status() == :missing
        assert {:ok, :generated} = MlDsaKey.generate(authorize?: false)
        assert {:ok, :exists} = MlDsaKey.generate(authorize?: false)
      end)

      assert MlDsaKey.status() == :available
      assert Repo.aggregate(SigningKey, :count) == 1
    end

    @tag :ml_dsa
    test "losing to a row that can't sign is an error naming its state" do
      store!(public_only())
      assert {:error, :rejected} = MlDsaKey.generate(authorize?: false)
      Repo.delete_all(SigningKey)

      store!(public_only(), %{sealed_public_key: "whatever"})
      assert {:error, :undecryptable} = MlDsaKey.generate(authorize?: false)
      Repo.delete_all(SigningKey)

      key = ml_dsa_key()
      store_pair!(key)
      configure_keys!(revoked_key_ids: [key_id(key)])
      assert {:error, {:revoked, _id}} = MlDsaKey.generate(authorize?: false)
    end

    test "is refused to anyone but a platform admin, with no key made" do
      editor =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "mldsa-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :editor
        })

      for actor <- [editor, nil] do
        assert {:error, %Ash.Error.Forbidden{} = error} = MlDsaKey.generate(actor: actor)
        assert is_binary(MlDsaKey.describe(error))
      end

      assert Repo.aggregate(SigningKey, :count) == 0
    end
  end
end
