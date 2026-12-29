defmodule KilnCMS.Provenance.StoredRsaKeyTest do
  @moduledoc """
  The generated RSA signing key is used only when Kiln sealed it
  (`KilnCMS.Provenance.StoredRsaKey`): what is refused, a key from an earlier
  release included, and an operator accepting one by its id.
  """
  # async: false: the provenance config and the cached key are VM-global.
  use KilnCMS.DataCase, async: false
  @moduletag :capture_log

  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import KilnCMS.Test.ProvenanceKeys
  import KilnCMS.Test.Upgrades, only: [events: 1, user: 1]

  alias KilnCMS.Firing
  alias KilnCMS.Keys
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.Signer
  alias KilnCMS.Provenance.StoredKeys
  alias KilnCMS.Provenance.StoredRsaKey
  alias KilnCMS.Release
  alias KilnCMS.Repo
  alias KilnCMS.Test.SecretKeyBaseRotation

  setup do
    configure!(signing_key: {:env, %{"var" => "KILN_TEST_UNSET_SRK"}})
    ml_dsa_supported!(false)
    {:ok, :generated} = Provenance.ensure_key(user(:admin))
    Provenance.forget_stored_key()
    %{row: row()}
  end

  defp row, do: Firing.get_provenance_settings!(authorize?: false)

  defp change_row!(changes) do
    {1, _} = Repo.update_all("provenance_settings", set: changes)
    Provenance.forget_stored_key()
    row()
  end

  defp another_key do
    {:ok, key} = Signing.generate(:rsa)
    key
  end

  # `key` in the columns earlier releases used, with `private` as the ciphertext.
  defp unsealed(key, private) do
    [
      sealed_private_key: nil,
      private_key_encrypted: private,
      public_key_pem: Signing.public_to_pem(key.public),
      key_id: key_id(key)
    ]
  end

  defp encrypted(key), do: key |> Signing.private_to_pem() |> String.trim() |> Vault.encrypt()

  defp mount! do
    var = "KILN_TEST_SRK_#{System.unique_integer([:positive])}"
    System.put_env(var, Keys.generate_rsa_pem())
    on_exit(fn -> System.delete_env(var) end)
    configure_keys!(signing_key: {:env, %{"var" => var}})
  end

  defp assert_refused(key_id) do
    assert Provenance.stored_key() == {:error, :unverified_stored_key}
    assert Provenance.key_status() == :unverified
    assert {:error, :unverified_stored_key} = Signer.signing_key()
    assert {:error, :unverified_stored_key} = Signer.sign("payload")
    assert {:error, _reason} = Signer.public_key_info()
    assert {:error, {:unknown_key_id, ^key_id}} = Signer.verify("payload", "AAAA", key_id)
  end

  test "a generated key is sealed, signs and verifies", %{row: row} do
    assert {:ok, pem} = Vault.unseal(row.sealed_private_key)
    assert pem =~ "PRIVATE KEY"
    assert row.private_key_encrypted == <<>>
    assert Provenance.key_status() == :available
    assert {:ok, signature} = Signer.sign("payload")
    assert {:ok, true} = Signer.verify("payload", signature, row.key_id)
  end

  test "a sealed key opens only as a seal", %{row: row} do
    org = KilnCMS.Accounts.default_org_id()

    KilnCMS.CMS.save_site_mail_relay!(
      %{
        host: "smtp.example.com",
        port: 587,
        username: "apikey",
        password: "s3cret-pass",
        from_email: "news@site.example"
      },
      tenant: org,
      authorize?: false
    )

    opened = fn ciphertext ->
      {1, _} = Repo.update_all("site_mail_relays", set: [password_encrypted: ciphertext])

      with {:site, config, _from} <- KilnCMS.Mail.SiteRelay.resolve(org),
           do: config[:password]
    end

    # Stored as 1.18.1 did, it opens like any other secret.
    unseal_rsa_key!()
    assert {:ok, key} = Signing.private_from_pem(opened.(row().private_key_encrypted))
    assert key_id(key) == row.key_id

    # Sealed, by accepting that one or by generating one, it doesn't.
    assert {:ok, accepted} =
             Firing.trust_provenance_rsa_key(row(), row.key_id, actor: MlDsaKey.shell())

    for %{sealed_private_key: sealed, private_key_encrypted: old} <- [row, accepted] do
      assert old == <<>>
      assert opened.(sealed) == {:error, :credentials_unreadable}
    end
  end

  describe "a key Kiln didn't seal" do
    test "is refused when it is encrypted and not sealed" do
      key = another_key()

      {:ok, account} =
        KilnCMS.Social.create_account(
          %{
            provider: :mastodon,
            handle: "example",
            instance_url: "https://social.example",
            credential: Signing.private_to_pem(key)
          },
          actor: user(:admin),
          tenant: KilnCMS.Accounts.default_org_id()
        )

      # The vault opens it, so what is missing is the seal.
      assert {:ok, pem} = Vault.decrypt(account.credential_encrypted)
      assert {:ok, ^key} = Signing.private_from_pem(pem)

      change_row!(unsealed(key, account.credential_encrypted))
      assert_refused(key_id(key))
    end

    test "is refused in either column, and beside a seal of something else" do
      key = another_key()

      for sealed <- [encrypted(key), StoredKeys.seal(key.public), Vault.seal("text"), "junk"],
          private <- [encrypted(key), <<>>] do
        change_row!(Keyword.put(unsealed(key, private), :sealed_private_key, sealed))
        assert {:error, _refused} = StoredRsaKey.open(row())
        refute Provenance.key_available?()
      end
    end

    @tag :ml_dsa
    test "is refused when it is the ML-DSA-65 row's sealed key" do
      {:ok, ml_dsa} = Signing.generate(:mldsa65)
      sealed = store_pair!(ml_dsa).private_key_encrypted
      change_row!(sealed_private_key: sealed)
      assert Provenance.key_status() == :unverified
    end

    test "is not used in place of the sealed one beside it", %{row: %{key_id: id} = row} do
      key = another_key()

      change_row!(
        Keyword.put(unsealed(key, encrypted(key)), :sealed_private_key, row.sealed_private_key)
      )

      assert {:ok, %{key_id: ^id}} = KeyRegistry.current()
    end

    test "is refused with a value that `encrypt/1` made, whatever it holds" do
      key = another_key()
      public = public_only()
      {:ok, contents} = Vault.unseal(StoredKeys.seal(public))

      [private, seal] =
        for bytes <- [Signing.private_to_pem(key), contents] do
          editor = user(:editor)
          id = Ecto.UUID.dump!(editor.id)
          Repo.query!("UPDATE users SET totp_secret = $1 WHERE id = $2", [bytes, id])
          assert %{encrypted: 1} = KilnCMS.Accounts.TotpSecretBackfill.run()

          %{rows: [[ciphertext]]} =
            Repo.query!("SELECT totp_secret_encrypted FROM users WHERE id = $1", [id])

          assert Vault.decrypt(ciphertext) == {:ok, bytes}
          ciphertext
        end

      change_row!(Keyword.put(unsealed(key, private), :sealed_private_key, private))
      assert_refused(key_id(key))

      # The ML-DSA-65 keys rest on seals too.
      row = store!(public, %{sealed_public_key: seal})
      assert StoredKeys.check(row) == {:error, :undecryptable}
    end

    test "is refused when it is Kiln's own from an earlier release", %{row: row} do
      unseal_rsa_key!()
      assert_refused(row.key_id)
    end

    test "is not trusted as retired beside a mounted key either" do
      key = another_key()
      change_row!(unsealed(key, encrypted(key)))
      mount!()

      assert Provenance.key_status() == :available
      refute Enum.any?(KeyRegistry.retired(), &(&1.key_id == key_id(key)))
      {:ok, %{"keys" => keys}} = Signer.public_key_info()
      refute Enum.any?(keys, &(&1["key_id"] == key_id(key)))
    end

    test "is not replaced by generating one, and is logged once, with no key in it" do
      key = another_key()
      change_row!(unsealed(key, encrypted(key)))
      before = row()

      log =
        capture_log(fn ->
          Provenance.stored_key()
          Provenance.stored_key()
        end)

      assert length(String.split(log, "not one Kiln is known to have put there")) == 2
      refute log =~ "PRIVATE KEY"

      assert {:error, :unverified_stored_key} = Provenance.ensure_key(user(:admin))
      assert :ok = Provenance.GenerateKeyWorker.perform(%Oban.Job{args: %{}})
      assert row() == before
    end
  end

  test "a mounted key that can't be read isn't blamed on the stored one" do
    unseal_rsa_key!()
    configure_keys!(signing_key: {:file, %{"path" => "/nonexistent/kiln-provenance.pem"}})
    assert Provenance.key_status() == :missing
  end

  test "what an ML-DSA-65 key signed beside it doesn't verify by itself", %{row: row} do
    id = "sha256:other"
    verifies = &MlDsaKey.verifies(id, :ok, [%{key_id: id}], &1)
    ml_dsa_supported!(true)
    assert verifies.(Provenance.key_status()) == :yes
    unseal_rsa_key!()
    assert verifies.(Provenance.key_status()) == :signatures_only
    assert row.key_id != id
  end

  test "a key no secret opens is still undecryptable, not unverified" do
    SecretKeyBaseRotation.rotate_to(SecretKeyBaseRotation.new_secret(), previous: [])
    Provenance.forget_stored_key()
    assert Provenance.key_status() == :undecryptable
  end

  test "re-encrypting under a new secret keeps the key usable", %{row: %{key_id: id}} do
    old = SecretKeyBaseRotation.rotate_to(SecretKeyBaseRotation.new_secret())
    Provenance.forget_stored_key()
    assert Provenance.key_status() == :available

    KilnCMS.Keys.Reencrypt.run(old_secret_key_bases: [old])
    Application.put_env(:kiln_cms, Vault, previous_secret_key_bases: [])
    Provenance.forget_stored_key()
    assert {:ok, %{key_id: ^id}} = KeyRegistry.current()
  end

  test "a key from an earlier release can be accepted after a re-encryption", %{row: row} do
    unseal_rsa_key!()
    old = SecretKeyBaseRotation.rotate_to(SecretKeyBaseRotation.new_secret())
    KilnCMS.Keys.Reencrypt.run(old_secret_key_bases: [old])
    Application.put_env(:kiln_cms, Vault, previous_secret_key_bases: [])

    assert_refused(row.key_id)
    shell = MlDsaKey.shell()
    assert {:ok, _row} = Firing.trust_provenance_rsa_key(row(), row.key_id, actor: shell)
    Provenance.forget_stored_key()
    assert Provenance.key_status() == :available
  end

  test "the migration that would destroy a sealed key can't be rolled back" do
    [{guard, _}] =
      Code.require_file(
        "priv/repo/migrations/20261227054148_keep_the_sealed_rsa_key_on_rollback.exs"
      )

    down = fn ->
      Ecto.Migration.Runner.run(Repo, Repo.config(), 1, guard, :forward, :down, :down, log: false)
    end

    assert_raise RuntimeError, ~r/only copy of the RSA/, down
    unseal_rsa_key!()
    down.()
  end

  describe "trust_provenance_rsa_key/1" do
    defp trust(key_id \\ nil, serving? \\ true) do
      {result, out} = with_io(fn -> Release.run_trust_provenance_rsa_key(key_id, serving?) end)
      with {:error, message} <- result, do: assert(out =~ message)
      refute out =~ "BEGIN"
      {result, out}
    end

    test "shows the id worked out from the key, not the one in the row", %{row: %{key_id: id}} do
      assert {{:ok, ^id}, out} = trust()
      assert out =~ "Kiln accepts it"

      unseal_rsa_key!()
      change_row!(key_id: "sha256:lie")
      assert {{:ok, ^id}, out} = trust()
      assert out =~ "proves nothing by itself"
      assert out =~ ~s|trust_provenance_rsa_key("#{id}")|
      assert Provenance.key_status() == :unverified
      assert events(:provenance_key_trusted) == []
    end

    test "accepts the key it names, repairs the row and records it", %{row: row} do
      id = row.key_id
      unseal_rsa_key!()
      change_row!(key_id: "sha256:lie", public_key_pem: "lie")
      ml_dsa_supported!(true)

      assert {{:ok, ^id}, _out} = trust(" " <> String.upcase(id) <> " ")
      assert Provenance.key_status() == :available
      assert %{key_id: ^id, public_key_pem: pem} = row()
      assert pem == row.public_key_pem
      assert row().private_key_encrypted == <<>>

      # The ML-DSA-65 key's job gave up while there was no RSA key to sign beside.
      assert_enqueued(worker: Provenance.GenerateMlDsaKeyWorker)

      assert [event] = events(:provenance_key_trusted)
      assert %{actor_id: nil, metadata: %{"key_id" => ^id, "via" => "release"}} = event
      assert event.target_id == row.id

      # Again: nothing to do, so nothing is recorded.
      assert {{:ok, ^id}, _out} = trust(id)
      assert [_one] = events(:provenance_key_trusted)
    end

    test "says that another id is not the stored key's, also when that one is accepted",
         %{row: %{key_id: id}} do
      other = key_id(another_key())

      for named <- [other, "sha256:lie", ""] do
        assert {{:error, message}, out} = trust(named)
        assert message =~ "not the stored key's"
        assert message =~ id
        refute out =~ "Nothing changed"
      end

      # However it is written, the stored key's own id is no mismatch.
      assert {{:ok, ^id}, _out} = trust(" " <> String.upcase(id) <> " ")
      assert events(:provenance_key_trusted) == []
    end

    test "says to fire everything again once it is accepted", %{row: %{key_id: id}} do
      unseal_rsa_key!()
      assert {{:ok, ^id}, out} = trust(id)
      assert out =~ "KilnCMS.Firing.Sweep.run()"
    end

    test "refuses any other id, a key that doesn't open and what is no key", %{row: row} do
      unseal_rsa_key!()

      for id <- [key_id(another_key()), "sha256:lie", ""] do
        assert {{:error, _message}, _out} = trust(id)
      end

      for private <- ["junk", Vault.encrypt("a password")] do
        change_row!(private_key_encrypted: private)
        assert {{:error, _message}, _out} = trust(row.key_id)
        assert {{:error, _message}, _out} = trust()
      end

      assert row().sealed_private_key == nil
      assert events(:provenance_key_trusted) == []
    end

    test "judges the key stored now, not the one in the row it was given", %{row: row} do
      unseal_rsa_key!()
      stale = row()
      key = another_key()
      change_row!(unsealed(key, encrypted(key)))

      assert {:error, %Ash.Error.Invalid{}} =
               Firing.trust_provenance_rsa_key(stale, row.key_id, actor: MlDsaKey.shell())

      assert Provenance.key_status() == :unverified
    end

    test "says when there is none, and is refused under eval", %{row: row} do
      unseal_rsa_key!()
      assert {{:error, message}, _out} = trust(row.key_id, false)
      assert message =~ "rpc"
      assert row().sealed_private_key == nil

      Repo.delete_all("provenance_settings")
      assert {{:error, message}, _out} = trust()
      assert message =~ "No RSA provenance signing key"
    end

    test "is for the shell on the server alone, a platform admin included", %{row: %{key_id: id}} do
      unseal_rsa_key!()
      unsealed = row()

      for actor <- [user(:admin), user(:editor), nil, KilnCMS.SystemActor.new(:security)] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Firing.trust_provenance_rsa_key(unsealed, id, actor: actor)
      end

      assert row().sealed_private_key == nil
      shell = MlDsaKey.shell()
      assert {:error, %Ash.Error.Forbidden{}} = Firing.generate_provenance_key(actor: shell)
      assert {:ok, _row} = Firing.trust_provenance_rsa_key(unsealed, id, actor: shell)
    end
  end
end
