defmodule KilnCMS.ProvenanceDefaultTest do
  @moduledoc """
  Provenance on by default (#1929): the key `/setup` generates, the fallback to
  it when no key is mounted, signing at fire time, and the coverage number.
  """
  # async: false — provenance config, env vars and the cached stored key are
  # VM-global.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts.Bootstrap
  alias KilnCMS.CMS
  alias KilnCMS.Keys
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Test.SecretKeyBaseRotation

  import ExUnit.CaptureLog

  setup do
    prev = Application.get_env(:kiln_cms, Provenance)

    # On, with the compiled default's shape — an env var — pointed at one
    # that is certainly unset, so only the generated key can sign.
    Application.put_env(:kiln_cms, Provenance,
      enabled: true,
      signing_key: {:env, %{"var" => "KILN_TEST_UNSET_#{System.unique_integer([:positive])}"}}
    )

    Provenance.forget_stored_key()

    on_exit(fn ->
      Application.put_env(:kiln_cms, Provenance, prev)
      # The stored key is cached VM-wide and the row it came from is rolled
      # back with this test's sandbox: forget it, or every later test signs.
      Provenance.forget_stored_key()
    end)

    :ok
  end

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "provd-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp publish!(actor) do
    page =
      CMS.create_page!(%{title: "Signed", slug: "provd-#{System.unique_integer([:positive])}"},
        actor: actor
      )

    CMS.publish_page!(page, actor: actor)
    drain_oban()
    page
  end

  defp stored_manifest(page) do
    {:ok, artifact} =
      KilnCMS.Firing.get_artifact(:page, page.id, :json, authorize?: false, tenant: page.org_id)

    artifact.manifest
  end

  describe "with no key" do
    test "nothing signs, and the error still names the variable to set" do
      refute Provenance.key_available?()
      assert {:error, {:env_var_unset, "KILN_TEST_UNSET_" <> _}} = Keys.fetch(:provenance)
    end

    test "artifacts fire unsigned rather than being refused" do
      page = publish!(admin())
      assert stored_manifest(page) == nil
      assert %{total: 1, signed: 0, verifiable: 0, share: +0.0} = Provenance.coverage(page.org_id)
    end
  end

  describe "the generated key" do
    test "/setup generates one for the admin it creates" do
      assert {:ok, admin, []} =
               Bootstrap.create_first_admin(%{
                 email: "first-#{System.unique_integer([:positive])}@example.com",
                 password: "password123456",
                 password_confirmation: "password123456"
               })

      assert Provenance.key_available?()

      assert {:ok, %{key_id: "sha256:" <> _}} =
               KilnCMS.Firing.get_provenance_settings(actor: admin)
    end

    test "signs when no key is mounted, and every fire stores its manifest" do
      actor = admin()
      assert {:ok, :generated} = Provenance.ensure_key(actor)
      assert {:ok, :exists} = Provenance.ensure_key(actor)

      page = publish!(actor)
      manifest = stored_manifest(page)

      {:ok, %{key_id: key_id}} = KeyRegistry.current()
      assert manifest["signature"]["key_id"] == key_id
      assert %{total: 1, signed: 1, verifiable: 1, share: 1.0} = Provenance.coverage(page.org_id)
    end

    test "is written once: a second generate is refused, never a replacement" do
      actor = admin()
      {:ok, _} = KilnCMS.Firing.generate_provenance_key(actor: actor)
      assert {:error, _} = KilnCMS.Firing.generate_provenance_key(actor: actor)
    end

    test "only a platform admin may generate it" do
      editor =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "provd-ed-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :editor
        })

      assert {:error, %Ash.Error.Forbidden{}} =
               KilnCMS.Firing.generate_provenance_key(actor: editor)
    end

    test "a mounted key wins, and the generated one keeps verifying as retired" do
      actor = admin()
      {:ok, _} = Provenance.ensure_key(actor)
      page = publish!(actor)
      signed_with = stored_manifest(page)["signature"]["key_id"]

      pem = Keys.generate_rsa_pem()
      var = "KILN_TEST_PROV_MOUNTED_#{System.unique_integer([:positive])}"
      System.put_env(var, pem)
      on_exit(fn -> System.delete_env(var) end)
      cfg = Application.get_env(:kiln_cms, Provenance)

      Application.put_env(
        :kiln_cms,
        Provenance,
        Keyword.put(cfg, :signing_key, {:env, %{"var" => var}})
      )

      assert {:ok, ^pem} = Keys.fetch(:provenance)
      assert {:ok, %{key_id: current}} = KeyRegistry.current()
      refute current == signed_with
      assert Enum.any?(KeyRegistry.retired(), &(&1.key_id == signed_with))

      {:ok, artifact} =
        KilnCMS.Firing.get_artifact(:page, page.id, :json, authorize?: false, tenant: page.org_id)

      assert {:verified, _} = Provenance.verdict(artifact)
    end

    test "a mounted file that cannot be read fails loudly instead of falling back" do
      {:ok, _} = Provenance.ensure_key(admin())
      cfg = Application.get_env(:kiln_cms, Provenance)

      Application.put_env(
        :kiln_cms,
        Provenance,
        Keyword.put(cfg, :signing_key, {:file, %{"path" => "/nonexistent/kiln-provenance.pem"}})
      )

      assert {:error, {:unreadable, _path, _posix}} = Keys.fetch(:provenance)
    end
  end

  describe "a generated key SECRET_KEY_BASE no longer opens (#3699)" do
    @describetag :capture_log

    setup do
      actor = admin()
      {:ok, :generated} = Provenance.ensure_key(actor)

      # Rotated with the old secret lost: no PREVIOUS_SECRET_KEY_BASE.
      SecretKeyBaseRotation.rotate_to(SecretKeyBaseRotation.new_secret(), previous: [])
      Provenance.forget_stored_key()

      %{actor: actor}
    end

    test "is reported as undecryptable, not as no key" do
      assert {:error, :decrypt_failed} = Provenance.stored_key()
      assert Provenance.key_status() == :undecryptable
      refute Provenance.key_available?()
    end

    test "is not regenerated: the singleton row would refuse it", %{actor: actor} do
      assert {:error, :stored_key_undecryptable} = Provenance.ensure_key(actor)
      # Nor by the key worker, which would otherwise retry the refused insert.
      assert :ok = KilnCMS.Provenance.GenerateKeyWorker.perform(%Oban.Job{args: %{}})
      assert {:ok, _the_one_row} = KilnCMS.Firing.get_provenance_settings(authorize?: false)
    end

    test "fires unsigned, logging it once rather than once per fire", %{actor: actor} do
      log =
        capture_log(fn ->
          first = publish!(actor)
          second = publish!(actor)
          assert stored_manifest(first) == nil
          assert stored_manifest(second) == nil
        end)

      assert length(String.split(log, "signing key cannot be decrypted")) == 2
      assert log =~ "re-fire existing content"
      # Registering a public half read from the row is not advised as it stands.
      refute log =~ "SELECT public_key_pem"
    end

    test "is not reported once a key is mounted" do
      var = "KILN_TEST_PROV_MOUNTED_#{System.unique_integer([:positive])}"
      System.put_env(var, Keys.generate_rsa_pem())
      on_exit(fn -> System.delete_env(var) end)
      cfg = Application.get_env(:kiln_cms, Provenance)

      Application.put_env(
        :kiln_cms,
        Provenance,
        Keyword.put(cfg, :signing_key, {:env, %{"var" => var}})
      )

      assert Provenance.key_available?()
      assert {:ok, :exists} = Provenance.ensure_key(admin())
    end
  end

  describe "revoking the generated key" do
    defp revoke!(key_id) do
      cfg = Application.get_env(:kiln_cms, Provenance)
      Application.put_env(:kiln_cms, Provenance, Keyword.put(cfg, :revoked_key_ids, [key_id]))
    end

    defp mount_new_key! do
      var = "KILN_TEST_PROV_MOUNTED_#{System.unique_integer([:positive])}"
      System.put_env(var, Keys.generate_rsa_pem())
      on_exit(fn -> System.delete_env(var) end)
      cfg = Application.get_env(:kiln_cms, Provenance)

      Application.put_env(
        :kiln_cms,
        Provenance,
        Keyword.put(cfg, :signing_key, {:env, %{"var" => var}})
      )
    end

    defp artifact(page) do
      {:ok, artifact} =
        KilnCMS.Firing.get_artifact(:page, page.id, :json, authorize?: false, tenant: page.org_id)

      artifact
    end

    # Signed with RSA alone: beside a valid ML-DSA-65 signature a revoked RSA key
    # doesn't stop a manifest verifying (`Provenance.VerdictTest`).
    test "once replaced by a mounted key, a revoked generated key stops verifying" do
      KilnCMS.Test.ProvenanceKeys.ml_dsa_supported!(false)
      actor = admin()
      {:ok, _} = Provenance.ensure_key(actor)
      page = publish!(actor)
      signed_with = stored_manifest(page)["signature"]["key_id"]

      mount_new_key!()
      assert {:verified, _} = Provenance.verdict(artifact(page))

      revoke!(signed_with)

      refute Enum.any?(KeyRegistry.retired(), &(&1.key_id == signed_with))
      assert {:error, {:revoked_key_id, ^signed_with}} = KeyRegistry.verifier(signed_with)
      assert {:unverifiable, %{"reason" => "revoked_key"}} = Provenance.verdict(artifact(page))
      assert %{total: 1, signed: 1, verifiable: 0} = Provenance.coverage(page.org_id)
      # The mounted key still signs.
      assert Provenance.key_available?()
    end

    test "while it is still the active key, nothing signs and nothing is generated" do
      actor = admin()
      {:ok, :generated} = Provenance.ensure_key(actor)
      {:ok, %{key_id: key_id}} = KeyRegistry.current()

      revoke!(key_id)

      assert Provenance.key_status() == {:revoked, key_id}
      refute Provenance.key_available?()
      assert {:error, {:revoked_key_id, ^key_id}} = Provenance.ensure_key(actor)

      page = publish!(actor)
      assert stored_manifest(page) == nil
    end

    test "the key worker generates nothing when the generated key is revoked and nothing is mounted" do
      {:ok, :generated} = Provenance.ensure_key(admin())
      {:ok, stored_pem} = Provenance.stored_key()
      {:ok, %{key_id: key_id}} = KeyRegistry.current()
      revoke!(key_id)

      # A clean no-op, not an attempt the singleton row then refuses (which
      # Oban would retry, and log, three times).
      assert :ok = KilnCMS.Provenance.GenerateKeyWorker.perform(%Oban.Job{args: %{}})

      Provenance.forget_stored_key()
      assert {:ok, ^stored_pem} = Provenance.stored_key()
      assert Provenance.key_status() == {:revoked, key_id}
    end

    test "the key worker does not generate beside a revoked mounted key" do
      mount_new_key!()
      {:ok, %{key_id: key_id}} = KeyRegistry.current()
      revoke!(key_id)

      assert :ok = KilnCMS.Provenance.GenerateKeyWorker.perform(%Oban.Job{args: %{}})

      assert {:error, _none} = Provenance.stored_key()
      assert Provenance.key_status() == {:revoked, key_id}
    end
  end

  test "coverage counts artifacts whose key this instance no longer holds as signed, not verifiable" do
    actor = admin()
    {:ok, _} = Provenance.ensure_key(actor)
    page = publish!(actor)

    # As a row this release fires has it, then as one fired before the ids had
    # a column of their own (#3829).
    for key_ids <- ["ARRAY['sha256:gone']", "NULL"] do
      KilnCMS.Repo.query!(
        "UPDATE published_artifacts SET manifest = jsonb_set(manifest, '{signature,key_id}', '\"sha256:gone\"'), manifest_key_ids = #{key_ids} WHERE document_id = $1",
        [Ecto.UUID.dump!(page.id)]
      )

      assert %{total: 1, signed: 1, verifiable: 0} = Provenance.coverage(page.org_id)
    end
  end

  describe "manifest_key_ids (#3829)" do
    import KilnCMS.Test.ProvenanceKeys, only: [public_only: 0, store!: 1]

    defp key_ids(page) do
      %{rows: rows} =
        KilnCMS.Repo.query!(
          "SELECT DISTINCT manifest IS NULL, manifest_key_ids FROM published_artifacts WHERE document_id = $1",
          [Ecto.UUID.dump!(page.id)]
        )

      rows
    end

    defp upsert_manifest!(page, manifest) do
      KilnCMS.Firing.upsert_artifact!(
        %{
          document_type: :page,
          document_id: page.id,
          surface: :json,
          body: %{},
          fired_at: DateTime.utc_now(),
          manifest: manifest
        },
        actor: KilnCMS.SystemActor.new(:firing),
        tenant: page.org_id
      )
    end

    test "is written with each fire and cleared by an unsigned one" do
      actor = admin()
      {:ok, _} = Provenance.ensure_key(actor)
      page = publish!(actor)
      {:ok, %{key_id: key_id}} = KeyRegistry.current()
      # And the ML-DSA-65 key's, where this runtime could make one.
      ml_dsa_ids = Enum.map(KeyRegistry.additional(), & &1.key_id)
      assert key_ids(page) == [[false, [key_id | ml_dsa_ids]]]

      cfg = Application.get_env(:kiln_cms, Provenance)
      Application.put_env(:kiln_cms, Provenance, Keyword.put(cfg, :revoked_key_ids, [key_id]))
      KilnCMS.Firing.refire!("page", [page.id], actor: actor, tenant: page.org_id)
      drain_oban()

      assert key_ids(page) == [[true, nil]]
      assert %{total: 1, signed: 0, verifiable: 0} = Provenance.coverage(page.org_id)
    end

    test "names both keys, and coverage needs both, with or without the column" do
      actor = admin()
      {:ok, _} = Provenance.ensure_key(actor)
      page = publish!(actor)
      {:ok, %{key_id: rsa_id}} = KeyRegistry.current()
      # The ML-DSA-65 key `ensure_key/1` made, where this runtime has one: one
      # nobody holds the private half of takes its place.
      KilnCMS.Repo.delete_all(KilnCMS.Provenance.SigningKey)
      public = public_only()
      id = KilnCMS.Test.ProvenanceKeys.key_id(public)

      upsert_manifest!(page, %{
        "signature" => %{"key_id" => rsa_id, "additional" => [%{"key_id" => id}]}
      })

      assert %{manifest_key_ids: [^rsa_id, ^id]} =
               KilnCMS.Firing.get_artifact!(:page, page.id, :json,
                 actor: KilnCMS.SystemActor.new(:firing),
                 tenant: page.org_id
               )

      assert %{signed: 1, verifiable: 0} = Provenance.coverage(page.org_id)
      store!(public)
      assert %{signed: 1, verifiable: 1} = Provenance.coverage(page.org_id)

      KilnCMS.Repo.query!("UPDATE published_artifacts SET manifest_key_ids = NULL")
      assert %{signed: 1, verifiable: 1} = Provenance.coverage(page.org_id)
      KilnCMS.Repo.delete_all(KilnCMS.Provenance.SigningKey)
      assert %{signed: 1, verifiable: 0} = Provenance.coverage(page.org_id)
    end

    test "coverage survives a hostile manifest on a row with no ids" do
      actor = admin()
      {:ok, _} = Provenance.ensure_key(actor)
      page = publish!(actor)
      {:ok, %{key_id: rsa_id}} = KeyRegistry.current()

      for signature <- [
            nil,
            1,
            "x",
            [],
            %{"key_id" => 1},
            %{"key_id" => rsa_id, "additional" => nil},
            %{"key_id" => rsa_id, "additional" => "x"},
            %{"key_id" => rsa_id, "additional" => [1, nil, %{}, %{"key_id" => nil}]}
          ] do
        upsert_manifest!(page, %{"signature" => signature})
        assert %{total: 1} = Provenance.coverage(page.org_id)
        KilnCMS.Repo.query!("UPDATE published_artifacts SET manifest_key_ids = NULL")
        assert %{total: 1} = Provenance.coverage(page.org_id)
      end
    end
  end
end
