defmodule KilnCMS.Mail.KeySourceTest do
  @moduledoc """
  The mail signing key and its source are sealed (`KilnCMS.Mail.KeySource`): what
  signs content and what doesn't, a key from an earlier release, and an operator
  accepting one by its id.
  """
  # async: false: the provenance config is VM-global.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo
  @moduletag :capture_log

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import KilnCMS.Test.ProvenanceKeys
  import KilnCMS.Test.Upgrades, only: [events: 1, user: 1]

  alias KilnCMS.Keys
  alias KilnCMS.Keys.Reencrypt
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Mail
  alias KilnCMS.Mail.KeySource
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.Signer
  alias KilnCMS.Release
  alias KilnCMS.Repo

  setup do
    configure!(signing_key: :dkim)
    ml_dsa_supported!(false)
    admin = user(:admin)
    %{admin: admin, settings: Mail.generate_dkim!(Mail.ensure_settings!(), actor: admin)}
  end

  defp change_row!(changes) do
    {1, _} = Repo.update_all("mail_settings", set: changes)
    Mail.get_settings()
  end

  # As releases up to 1.19.0 stored `pem`.
  defp store_as_1_19!(pem) do
    {:ok, public_key} = Keys.rsa_public_key_b64(pem)

    change_row!(
      dkim_key_provider: "database",
      dkim_key_provider_config: %{},
      sealed_dkim_source: nil,
      dkim_private_key_encrypted: Vault.encrypt(pem),
      dkim_public_key: public_key
    )
  end

  defp key_file!(pem) do
    path = Path.join(System.tmp_dir!(), "kiln-dkim-#{System.unique_integer([:positive])}.pem")
    File.write!(path, pem)
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp id(settings) do
    {:ok, %{key_id: key_id}} = KeySource.identify(settings)
    key_id
  end

  defp trust!(settings) do
    key_id = id(settings)
    out = capture_io(fn -> assert {:ok, ^key_id} = Release.trust_dkim_key(key_id) end)
    {Mail.get_settings(), out}
  end

  defp assert_signs_content do
    assert Provenance.key_status() == :available
    assert {:ok, signature} = Signer.sign("payload")
    assert {:ok, true} = Signer.verify("payload", signature)
  end

  defp assert_confirmed(row) do
    assert KeySource.status(row) == :confirmed
    assert row.dkim_private_key_encrypted == nil
    assert Keys.rsa_public_key_b64(mail_pem()) == {:ok, row.dkim_public_key}
    assert_signs_content()
  end

  defp assert_content_refused do
    assert Provenance.key_status() == :unconfirmed_mail_key
    assert {:error, :unconfirmed_mail_key} = Signer.sign("payload")
    assert {:error, :unconfirmed_mail_key} = Signer.signing_key()
    assert {:error, _reason} = Signer.public_key_info()
  end

  defp mail_pem do
    assert {:pem_plain, pem} = Mail.dkim_config()[:private_key]
    pem
  end

  # What a site's relay would send as its password with `ciphertext` in its column.
  defp as_relay_password(ciphertext) do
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

    {1, _} = Repo.update_all("site_mail_relays", set: [password_encrypted: ciphertext])

    with {:site, config, _from} <- KilnCMS.Mail.SiteRelay.resolve(org), do: config[:password]
  end

  test "a generated and a rotated key are confirmed, and sign mail and content", %{
    admin: admin,
    settings: settings
  } do
    assert_confirmed(settings)
    assert_confirmed(Mail.rotate_dkim!(settings, actor: admin))
  end

  test "the stored key doesn't open as another secret", %{settings: settings} do
    assert as_relay_password(settings.sealed_dkim_source) == {:error, :credentials_unreadable}

    # As 1.19.0 stored it, it does.
    pem = Keys.generate_rsa_pem()
    assert as_relay_password(store_as_1_19!(pem).dkim_private_key_encrypted) == pem
  end

  describe "a row changed outside Kiln" do
    test "a planted key doesn't sign content" do
      pem = Keys.generate_rsa_pem()
      row = store_as_1_19!(pem)

      assert KeySource.status(row) == :unconfirmed
      assert_content_refused()
    end

    test "a planted key beside the seal doesn't sign content either", %{settings: settings} do
      # Mail goes by the old column, which an older node may have rotated.
      pem = Keys.generate_rsa_pem()
      change_row!(dkim_private_key_encrypted: Vault.encrypt(pem))
      assert mail_pem() == pem
      assert_content_refused()

      change_row!(
        dkim_private_key_encrypted: nil,
        sealed_dkim_source: settings.sealed_dkim_source
      )

      assert_signs_content()
    end

    test "a secret encrypted elsewhere doesn't open as a seal" do
      change_row!(sealed_dkim_source: Vault.encrypt(Keys.generate_rsa_pem()))
      assert KeySource.status(Mail.get_settings()) == :undecryptable
      assert {:error, :decrypt_failed} = Signer.sign("payload")
      assert Provenance.key_status() == :unconfirmed_mail_key
      assert Mail.dkim_config() == nil
    end

    test "a seal made for another column isn't one of these, and a key can be generated", %{
      admin: admin
    } do
      row = change_row!(sealed_dkim_source: Vault.seal(Keys.generate_rsa_pem()))
      assert KeySource.status(row) == :none
      assert {:error, :no_key_generated} = Signer.sign("payload")

      Mail.generate_dkim!(row, actor: admin)
      assert_signs_content()
    end

    test "an older seal put back is stopped by revoking its key", %{
      admin: admin,
      settings: settings
    } do
      old_id = id(settings)
      Mail.rotate_dkim!(settings, actor: admin)

      change_row!(
        sealed_dkim_source: settings.sealed_dkim_source,
        dkim_public_key: settings.dkim_public_key
      )

      assert_signs_content()
      configure_keys!(revoked_key_ids: [old_id])
      assert Provenance.key_status() == {:revoked, old_id}
      assert {:error, {:revoked_key_id, ^old_id}} = Signer.sign("payload")
    end

    test "another file or variable doesn't sign content", %{admin: admin, settings: settings} do
      own = key_file!(Keys.generate_rsa_pem())
      theirs = key_file!(Keys.generate_rsa_pem())

      # An admin's account isn't enough: a database writer can give themselves one.
      row = Mail.configure_dkim_key_source!(settings, :file, %{"path" => own}, actor: admin)
      assert_content_refused()
      {row, out} = trust!(row)
      assert out =~ inspect(own)
      assert_signs_content()

      # The same source again, with a new key in the file.
      File.write!(own, Keys.generate_rsa_pem())
      row = Mail.configure_dkim_key_source!(row, :file, %{"path" => own}, actor: admin)
      assert_signs_content()

      Mail.configure_dkim_key_source!(row, :file, %{"path" => theirs}, actor: admin)
      assert_content_refused()

      change_row!(dkim_key_provider_config: %{"path" => theirs})
      assert_content_refused()

      # From a key stored in Kiln to a file.
      change_row!(
        dkim_key_provider: "database",
        dkim_key_provider_config: %{},
        sealed_dkim_source: settings.sealed_dkim_source,
        dkim_public_key: settings.dkim_public_key
      )

      assert_signs_content()
      change_row!(dkim_key_provider: "file", dkim_key_provider_config: %{"path" => theirs})
      assert_content_refused()
    end

    test "a changed public key is noticed" do
      {:ok, theirs} = Keys.rsa_public_key_b64(Keys.generate_rsa_pem())
      assert KeySource.status(change_row!(dkim_public_key: theirs)) == :unconfirmed
      assert_content_refused()
    end
  end

  describe "a key from an earlier release" do
    test "still signs mail, and content once it is rotated", %{admin: admin} do
      pem = Keys.generate_rsa_pem()
      row = store_as_1_19!(pem)
      assert mail_pem() == pem
      assert_content_refused()
      assert {:error, :unconfirmed_mail_key} = Provenance.ensure_key(admin)

      rotated = Mail.rotate_dkim!(row, actor: admin)
      assert rotated.dkim_private_key_encrypted == nil
      refute mail_pem() == pem
      assert_signs_content()
    end

    test "is accepted by its id, and keeps its selector" do
      pem = Keys.generate_rsa_pem()
      row = store_as_1_19!(pem)
      key_id = id(row)

      shown = capture_io(fn -> assert {:ok, ^key_id} = Release.trust_dkim_key() end)
      assert shown =~ "can't confirm"
      assert shown =~ "stored in the database"
      assert_content_refused()
      assert events(:provenance_key_trusted) == []

      capture_io(fn -> assert {:ok, ^key_id} = Release.trust_dkim_key(key_id) end)
      accepted = Mail.get_settings()
      assert accepted.dkim_private_key_encrypted == nil
      assert accepted.dkim_selector == row.dkim_selector
      assert mail_pem() == pem
      assert_signs_content()

      assert [event] = events(:provenance_key_trusted)
      assert event.metadata["key_id"] == key_id
      assert event.target_type == "mail_settings"

      # Again: nothing to do or to record.
      again = capture_io(fn -> assert {:ok, ^key_id} = Release.trust_dkim_key(key_id) end)
      assert again =~ "Kiln accepts it"
      assert [_one] = events(:provenance_key_trusted)
    end

    # The ML-DSA-65 key's boot job gave up while the key that signs content was refused.
    test "queues the second signing key once it is settled, if it signs content", %{admin: admin} do
      worker = KilnCMS.Provenance.GenerateMlDsaKeyWorker
      jobs = fn -> length(all_enqueued(worker: worker)) end
      ml_dsa_supported!(true)

      configure!(signing_key: nil)
      trust!(store_as_1_19!(Keys.generate_rsa_pem()))
      Mail.rotate_dkim!(Mail.get_settings(), actor: admin)
      assert jobs.() == 0

      configure!(signing_key: :dkim)
      trust!(store_as_1_19!(Keys.generate_rsa_pem()))
      assert jobs.() == 1

      Repo.delete_all(Oban.Job)
      Mail.rotate_dkim!(store_as_1_19!(Keys.generate_rsa_pem()), actor: admin)
      assert jobs.() == 1
    end

    @tag :ml_dsa
    test "queues no second signing key when there is one" do
      worker = KilnCMS.Provenance.GenerateMlDsaKeyWorker
      ml_dsa_supported!(true)
      configure!(signing_key: :dkim)
      trust!(store_as_1_19!(Keys.generate_rsa_pem()))
      assert [_one] = all_enqueued(worker: worker)
      assert :ok = worker.perform(%Oban.Job{})
      assert MlDsaKey.status() == :available

      # Refused again, and settled with the second key there: nothing to queue.
      Repo.delete_all(Oban.Job)
      trust!(store_as_1_19!(Keys.generate_rsa_pem()))
      assert all_enqueued(worker: worker) == []
    end

    test "is not accepted by another id, in a stopped node, or by a platform admin", %{
      admin: admin
    } do
      row = store_as_1_19!(Keys.generate_rsa_pem())
      other = "sha256:" <> String.duplicate("a", 64)

      capture_io(fn ->
        assert {:error, message} = Release.trust_dkim_key(other)
        assert message =~ "is not the mail signing key's"
        assert {:error, _needs_a_node} = Release.run_trust_dkim_key(id(row), false)
        assert {:error, _not_a_string} = Release.trust_dkim_key(:all)
      end)

      assert {:error, %Ash.Error.Invalid{}} =
               Mail.trust_dkim_key(row, other, actor: MlDsaKey.shell())

      for actor <- [admin, Mail.system(), nil] do
        assert {:error, %Ash.Error.Forbidden{}} = Mail.trust_dkim_key(row, id(row), actor: actor)
      end

      assert_content_refused()
      assert events(:provenance_key_trusted) == []
    end

    test "the action judges the row as it is when it is locked" do
      row = store_as_1_19!(Keys.generate_rsa_pem())
      key_id = id(row)
      store_as_1_19!(Keys.generate_rsa_pem())

      assert {:error, %Ash.Error.Invalid{}} =
               Mail.trust_dkim_key(row, key_id, actor: MlDsaKey.shell())
    end
  end

  test "a refusal is logged once, and again after the key was settled", %{admin: admin} do
    logged = fn ->
      log = capture_log(fn -> for _ <- 1..3, do: Signer.sign("payload") end)
      length(String.split(log, "content is set to be signed with the mail key")) - 1
    end

    row = store_as_1_19!(Keys.generate_rsa_pem())
    assert logged.() == 1
    assert logged.() == 0

    Mail.rotate_dkim!(row, actor: admin)
    assert logged.() == 0
    store_as_1_19!(Keys.generate_rsa_pem())
    assert logged.() == 1
  end

  test "a page with an old copy of the row replaces the key that is there", %{
    admin: admin,
    settings: stale
  } do
    path = key_file!(Keys.generate_rsa_pem())

    for replace <- [
          &Mail.rotate_dkim!(&1, actor: admin),
          &Mail.configure_dkim_key_source!(&1, :file, %{"path" => path}, actor: admin)
        ] do
      # Another node, of an older release, rotated it meanwhile.
      store_as_1_19!(Keys.generate_rsa_pem())
      replace.(stale)

      row = Mail.get_settings()
      assert row.dkim_private_key_encrypted == nil
      assert Keys.rsa_public_key_b64(mail_pem()) == {:ok, row.dkim_public_key}
    end
  end

  test "the migration that would destroy a sealed key can't be rolled back", %{admin: admin} do
    [{guard, _}] =
      Code.require_file(
        "priv/repo/migrations/20261230035817_keep_the_sealed_mail_key_on_rollback.exs"
      )

    run = fn direction ->
      Ecto.Migration.Runner.run(Repo, Repo.config(), 1, guard, :forward, :down, direction,
        log: false
      )
    end

    down = fn -> run.(:down) end
    assert_raise RuntimeError, ~r/only copy of the mail/, down

    # A later migration that replaces the statement runs this on its way up.
    run.(:up)

    # A key from before, and a file, are not only there.
    row = store_as_1_19!(Keys.generate_rsa_pem())
    down.()
    path = key_file!(Keys.generate_rsa_pem())
    trust!(Mail.configure_dkim_key_source!(row, :file, %{"path" => path}, actor: admin))
    down.()
  end

  test "the seal follows a change of SECRET_KEY_BASE", %{settings: settings} do
    old = String.duplicate("o", 64)
    {:ok, json} = Vault.unseal(settings.sealed_dkim_source)
    change_row!(sealed_dkim_source: Vault.seal(json, old))
    assert KeySource.status(Mail.get_settings()) == :undecryptable

    Reencrypt.run(old_secret_key_bases: [old])
    assert KeySource.status(Mail.get_settings()) == :confirmed
    assert_signs_content()
  end
end
