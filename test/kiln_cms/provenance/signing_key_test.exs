defmodule KilnCMS.Provenance.SigningKeyTest do
  @moduledoc """
  Stored and registered ML-DSA-65 keys (#3829): who may make one, which rows
  are trusted, and that everything RSA-only stays so with one present.
  """
  # async: false: the provenance config, SECRET_KEY_BASE and the log latch are
  # VM-global.
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.Test.ProvenanceKeys

  alias KilnCMS.Firing
  alias KilnCMS.Governance.VersionSignature
  alias KilnCMS.Keys.Reencrypt
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.Signer
  alias KilnCMS.Provenance.SigningKey
  alias KilnCMS.Provenance.StoredKeys
  alias KilnCMS.Repo
  alias KilnCMS.Test.SecretKeyBaseRotation

  setup do
    %{rsa: configure!()}
  end

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "sigkey-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp ids(entries), do: Enum.map(entries, & &1.key_id)

  describe "generating one" do
    @tag :ml_dsa
    test "stores a key that signs and is trusted, for a platform admin" do
      assert {:ok, row} = Firing.generate_provenance_signing_key(actor: user(:admin))
      assert row.alg == "ml-dsa-65"
      assert row.status == :active

      {:ok, pem} = Vault.decrypt(row.private_key_encrypted)
      {:ok, key} = Signing.private_from_pem(pem)
      {:ok, signature} = Signing.sign(key, "payload")

      assert [%{key_id: id, status: :active, public_key: public}] = KeyRegistry.additional()
      assert id == row.key_id
      assert {:ok, ^public} = KeyRegistry.manifest_verifier("ml-dsa-65", id)
      assert {:ok, true} = Signing.verify(public, "payload", signature)

      refute inspect(row) =~ inspect(row.private_key_encrypted)
    end

    @tag :ml_dsa
    test "never replaces the active one, and takes no key material" do
      admin = user(:admin)
      {:ok, _} = Firing.generate_provenance_signing_key(actor: admin)
      assert {:error, %Ash.Error.Invalid{}} = Firing.generate_provenance_signing_key(actor: admin)

      assert {:error, %Ash.Error.Invalid{}} =
               Firing.generate_provenance_signing_key(%{public_key_pem: "x"}, actor: admin)
    end

    test "is refused to anyone else, as is reading them" do
      row = store!(public_only())

      for actor <- [user(:editor), user(:viewer), nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Firing.generate_provenance_signing_key(actor: actor)

        assert {:ok, []} = Firing.list_provenance_signing_keys(actor: actor)
      end

      assert {:ok, [%{id: id}]} = Firing.list_provenance_signing_keys(actor: user(:admin))
      assert id == row.id
    end
  end

  test "one active key per algorithm; any number retired" do
    store!(public_only())
    store!(public_only(), %{status: :retired})
    store!(public_only(), %{status: :retired})
    assert [:active, :retired, :retired] = Enum.map(KeyRegistry.additional(), & &1.status)

    assert_raise Ash.Error.Invalid, fn -> store!(public_only()) end
  end

  describe "a row Kiln did not write" do
    # Each a way to plant or alter one with the database alone.
    defp forge(:no_seal), do: store!(public_only(), %{sealed_public_key: "whatever"})

    defp forge(:another_keys_seal),
      do: store!(public_only(), %{sealed_public_key: StoredKeys.seal(public_only())})

    defp forge(:unprefixed_seal) do
      public = public_only()
      unprefixed = "ml-dsa-65" <> <<0>> <> Base.decode64!(Signing.spki_b64(public))
      store!(public, %{sealed_public_key: Vault.encrypt(unprefixed)})
    end

    defp forge(:swapped_pem) do
      store!(public_only(), %{public_key_pem: Signing.public_to_pem(public_only())})
    end

    defp forge(:alg), do: store!(public_only(), %{alg: "rsa-sha256"})
    defp forge(:key_id), do: store!(public_only(), %{key_id: key_id(public_only())})
    defp forge(:not_a_key), do: store!(public_only(), %{public_key_pem: "not a key"})

    defp forge(:rsa_key) do
      {:ok, %{public: public}} = Signing.generate(:rsa)
      store!(public)
    end

    for kind <- [
          :no_seal,
          :another_keys_seal,
          :unprefixed_seal,
          :swapped_pem,
          :alg,
          :key_id,
          :not_a_key,
          :rsa_key
        ] do
      test "(#{kind}) is ignored, unpublished and logged once" do
        row = forge(unquote(kind))

        log =
          capture_log(fn ->
            for _ <- 1..3 do
              assert KeyRegistry.additional() == []

              assert {:error, {:unknown_key_id, _}} =
                       KeyRegistry.manifest_verifier(row.alg, row.key_id)
            end

            {:ok, info} = Signer.public_key_info()
            assert info["additional_keys"] == []
            refute Enum.any?(info["keys"], &(&1["key_id"] == row.key_id))
          end)

        assert [_before, _after] = String.split(log, "ignoring the signing key")
        assert log =~ row.id
        refute log =~ "BEGIN"
      end
    end

    test "leaves the sound rows trusted" do
      capture_log(fn ->
        good = store!(public_only())
        store!(public_only(), %{status: :retired, sealed_public_key: "whatever"})
        assert ids(KeyRegistry.additional()) == [good.key_id]
      end)
    end
  end

  # DDL inside the sandbox's transaction, rolled back with it.
  test "keys that can't be read are not reported as gone", %{rsa: rsa} do
    public = public_only()
    store!(public)
    body = %{"title" => "Trusted"}
    manifest = sign([rsa, public], body)
    revoked = "sha256:" <> String.duplicate("0", 64)
    configure_keys!(revoked_key_ids: [revoked])
    assert [{"provenance_revoked_key_unmatched", message}] = KeyRegistry.revocation_report()
    refute message =~ "could not be read"

    Repo.query!("ALTER TABLE provenance_signing_keys RENAME TO provenance_signing_keys_gone")

    assert StoredKeys.load() == {:error, :unavailable}
    assert KeyRegistry.additional() == []
    assert {:ok, %{"keys" => [_rsa]} = info} = Signer.public_key_info()
    refute Map.has_key?(info, "additional_keys")

    # Still reported: it may be a typo as well as one of the unread keys.
    assert [{"provenance_revoked_key_unmatched", message}] = KeyRegistry.revocation_report()
    assert message =~ "could be read just now"

    # The RSA signature is sound, but the other might not be: no verdict.
    assert {:unverifiable, %{"reason" => nil, "signatures" => signatures}} =
             KilnCMS.Provenance.verdict(%{manifest: manifest, body: body})

    assert Enum.map(signatures, & &1["result"]) == ["valid", "key_unavailable"]
    assert KilnCMS.Provenance.verify(manifest, body) == {:error, :keys_unavailable}
  end

  describe "the registry" do
    test "takes ML-DSA-65 public PEMs in both retired lists, beside RSA ones" do
      {:ok, rsa} = Signing.generate(:rsa)
      [inline, in_file] = [public_only(), public_only()]
      path = Path.join(System.tmp_dir!(), "kiln-mldsa-#{System.unique_integer([:positive])}.pem")
      File.write!(path, Signing.public_to_pem(in_file))
      on_exit(fn -> File.rm(path) end)

      configure_keys!(
        retired_keys: [Signing.public_to_pem(inline), Signing.public_to_pem(rsa.public)],
        retired_key_files: [path]
      )

      assert capture_log(fn ->
               assert ids(KeyRegistry.retired()) == [key_id(rsa)]
               assert ids(KeyRegistry.additional()) == [key_id(inline), key_id(in_file)]
             end) == ""

      assert Enum.map(KeyRegistry.additional(), & &1.status) == [:retired, :retired]
    end

    test "publishes a key stored and registered once, as the row says" do
      public = public_only()
      store!(public)
      configure_keys!(retired_keys: [Signing.public_to_pem(public)])
      assert [%{status: :active}] = KeyRegistry.additional()
    end

    test "gives verifier/1 and manifests' RSA lookup no ML-DSA key", %{rsa: rsa} do
      public = public_only()
      store!(public)
      id = key_id(public)

      assert {:error, {:unknown_key_id, ^id}} = KeyRegistry.verifier(id)
      assert {:error, {:unknown_key_id, ^id}} = KeyRegistry.manifest_verifier("rsa-sha256", id)
      assert {:ok, ^public} = KeyRegistry.manifest_verifier("ml-dsa-65", id)

      rsa_id = key_id(rsa)
      assert {:ok, {:rsa, record}} = KeyRegistry.manifest_verifier("rsa-sha256", rsa_id)
      assert {:ok, ^record} = KeyRegistry.verifier(rsa_id)

      assert {:error, {:unknown_key_id, ^rsa_id}} =
               KeyRegistry.manifest_verifier("ml-dsa-65", rsa_id)

      assert {:error, {:unknown_key_id, ^id}} = KeyRegistry.manifest_verifier("other", id)
    end

    test "revokes ML-DSA keys, inside a scope that resolved them, and knows their ids" do
      [stored, configured] = [public_only(), public_only()]
      store!(stored)
      configure_keys!(retired_keys: [Signing.public_to_pem(configured)])
      ids = Enum.map([stored, configured], &key_id/1)

      KeyRegistry.with_cache(fn ->
        assert ids(KeyRegistry.additional()) == ids
        configure_keys!(revoked_key_ids: ids)
        assert KeyRegistry.additional() == []

        for id <- ids do
          assert {:error, {:revoked_key_id, ^id}} = KeyRegistry.manifest_verifier("ml-dsa-65", id)
        end
      end)

      assert KeyRegistry.revocation_report() == []

      stray = "sha256:" <> String.duplicate("d", 64)
      configure_keys!(revoked_key_ids: [stray | ids])
      assert [{"provenance_revoked_key_unmatched", message}] = KeyRegistry.revocation_report()
      assert message =~ stray
    end

    test "reads the rows once in a scope, and every time outside one" do
      count = fn fun ->
        test = self()
        ref = make_ref()

        :telemetry.attach(
          ref,
          [:kiln_cms, :repo, :query],
          fn _event, _measurements, meta, _config ->
            if self() == test and meta[:source] == "provenance_signing_keys", do: send(test, ref)
          end,
          nil
        )

        fun.()
        :telemetry.detach(ref)

        Stream.repeatedly(fn -> receive(do: (^ref -> 1), after: (0 -> nil)) end)
        |> Enum.take_while(& &1)
        |> length()
      end

      read = fn -> for _ <- 1..3, do: KeyRegistry.additional() end
      assert count.(fn -> KeyRegistry.with_cache(read) end) == 1
      assert count.(read) == 3
      # What governance and every fire call reads none.
      assert count.(fn ->
               {KeyRegistry.current(), KeyRegistry.retired(), KeyRegistry.verifier("x")}
             end) == 0
    end
  end

  test "what governance calls is unchanged by a registered ML-DSA key" do
    identity = %{
      org_id: KilnCMS.Accounts.default_org_id(),
      resource_type: "page",
      source_id: Ecto.UUID.generate(),
      version_id: Ecto.UUID.generate(),
      version_inserted_at: DateTime.utc_now()
    }

    read = fn ->
      {KeyRegistry.current(), KeyRegistry.retired(), KeyRegistry.verifier(nil), Signer.key_id(),
       Signer.sign("payload"), VersionSignature.sign(identity)}
    end

    before = read.()
    [stored, configured] = [public_only(), public_only()]
    store!(stored)
    configure_keys!(retired_keys: [Signing.public_to_pem(configured)])

    assert read.() == before
    {_, _, _, _, {:ok, signature}, {version_signature, key_id}} = before
    assert {:ok, true} = Signer.verify("payload", signature, key_id)
    assert VersionSignature.verify(identity, version_signature, key_id) == :valid

    # Naming an ML-DSA key where only RSA signs: a key we don't hold.
    for id <- Enum.map([stored, configured], &key_id/1) do
      assert {:error, {:unknown_key_id, ^id}} = Signer.verify("payload", signature, id)
      assert VersionSignature.verify(identity, version_signature, id) == :unknown
    end
  end

  test "a SECRET_KEY_BASE rotation moves both sealed columns" do
    public = public_only()
    row = store!(public, %{private_key_encrypted: Vault.encrypt("the private half")})
    erased = store!(public_only(), %{status: :retired})

    old = SecretKeyBaseRotation.rotate_to(SecretKeyBaseRotation.new_secret(), previous: [])
    # Not re-encrypted: Kiln can't tell the rows are its own.
    assert capture_log(fn -> assert KeyRegistry.additional() == [] end) =~ "SECRET_KEY_BASE"

    reports = Reencrypt.run(old_secret_key_bases: [old])

    counts =
      for %{table: "provenance_signing_keys"} = report <- reports,
          into: %{},
          do: {report.column, Map.take(report, [:rotated, :empty, :unreadable])}

    assert counts == %{
             "private_key_encrypted" => %{rotated: 1, empty: 1, unreadable: []},
             "sealed_public_key" => %{rotated: 2, empty: 0, unreadable: []}
           }

    assert Enum.sort(ids(KeyRegistry.additional())) == Enum.sort([row.key_id, erased.key_id])

    [stored] = Repo.all(from k in SigningKey, where: k.id == ^row.id)
    assert {:ok, "the private half"} = Vault.decrypt(stored.private_key_encrypted)
  end
end
