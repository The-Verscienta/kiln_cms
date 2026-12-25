defmodule KilnCMS.Provenance.ManifestSigningTest do
  @moduledoc """
  The one or two signatures `Provenance.manifest_for/2` makes (#3829), and what
  a fire stores.
  """
  # async: false: the provenance config and the log latch are VM-global.
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.Test.ProvenanceKeys

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Page
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.Canonical
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.Signer
  alias KilnCMS.Provenance.SigningKey
  alias KilnCMS.Repo

  @body %{"title" => "Trusted", "rating" => 4.5}
  @page %Page{slug: "trusted", custom_fields: %{}}

  setup do
    rsa = configure!()
    ml_dsa_supported!(true)
    %{rsa: rsa}
  end

  defp artifact,
    do: %{surface: :json, body: @body, fired_at: DateTime.utc_now(), source_version_id: nil}

  defp manifest(artifact \\ artifact()) do
    {:ok, manifest} = Provenance.manifest_for(artifact, @page)
    # As it is stored and served.
    manifest |> Jason.encode!() |> Jason.decode!()
  end

  defp name(alg, key), do: %{"alg" => alg, "key_id" => key_id(key)}

  # Honest about its one signature, sound, and taken as it was before.
  defp assert_rsa_alone(manifest, rsa) do
    assert manifest["signed_with"] == [name("rsa-sha256", rsa)]
    assert Map.keys(manifest["signature"]) == ["alg", "key_id", "value"]
    assert {:ok, %{"verified" => true}} = Provenance.verify(manifest, @body)
    assert {:ok, %{"verified" => true}} = verify_as_1_18_1(manifest, @body)

    require_both!(true)
    assert {:error, :signature_required} = Provenance.verify(manifest, @body)
    require_both!(false)
  end

  describe "with both keys" do
    @describetag :ml_dsa

    setup do
      {:ok, ml_dsa} = Signing.generate(:mldsa65)
      store_pair!(ml_dsa)
      %{ml_dsa: ml_dsa}
    end

    test "both sign the same bytes, and signed_with names both", ctx do
      manifest = manifest()

      assert manifest["signed_with"] == [
               name("rsa-sha256", ctx.rsa),
               name("ml-dsa-65", ctx.ml_dsa)
             ]

      assert %{"alg" => "rsa-sha256", "additional" => [second]} = manifest["signature"]
      assert Map.delete(second, "value") == name("ml-dsa-65", ctx.ml_dsa)

      payload = manifest |> Map.delete("signature") |> Canonical.encode()

      for {key, value} <- [
            {ctx.rsa, manifest["signature"]["value"]},
            {ctx.ml_dsa, second["value"]}
          ] do
        assert {:ok, true} = Signing.verify(key.public, payload, Base.decode64!(value))
      end
    end

    test "it is verified in both modes, and by 1.18.1" do
      manifest = manifest()

      for both? <- [false, true] do
        require_both!(both?)
        assert {:ok, %{"verified" => true}} = Provenance.verify(manifest, @body)
        assert {:verified, _} = Provenance.verdict(%{manifest: manifest, body: @body})
      end

      assert {:ok, %{"verified" => true, "authentic" => true}} =
               verify_as_1_18_1(manifest, @body)
    end

    test "made twice, only the ML-DSA-65 signature differs" do
      artifact = artifact()
      [one, two] = [manifest(artifact), manifest(artifact)]
      value = ["signature", "additional", Access.at(0), "value"]

      refute get_in(one, value) == get_in(two, value)
      assert put_in(one, value, nil) == put_in(two, value, nil)
    end

    test "a mounted key signs instead of the stored one" do
      {:ok, mounted} = Signing.generate(:mldsa65)
      mount_ml_dsa!(Signing.private_to_pem(mounted))
      manifest = manifest()
      assert name("ml-dsa-65", mounted) in manifest["signed_with"]
      assert {:ok, %{"verified" => true}} = Provenance.verify(manifest, @body)
    end

    test "a revoked ML-DSA-65 key signs nothing", ctx do
      id = key_id(ctx.ml_dsa)
      configure_keys!(revoked_key_ids: [id])

      log = capture_log(fn -> assert_rsa_alone(manifest(), ctx.rsa) end)
      assert log =~ "#{id} is revoked"
    end
  end

  describe "with no ML-DSA-65 key to sign with" do
    # How each `MlDsaKey` problem comes about, `{:revoked, _}` aside: that needs
    # a real key, above.
    defp cause!(:missing), do: :ok
    defp cause!(:undecryptable), do: store!(public_only(), %{sealed_public_key: "whatever"})
    defp cause!(:rejected), do: store!(public_only())
    defp cause!(:unavailable), do: lose_signing_keys_table!()
    defp cause!(:unreadable), do: mount_ml_dsa!("not a key")
    defp cause!(:unsupported), do: ml_dsa_supported!(false)

    for problem <- [
          :missing,
          :undecryptable,
          :rejected,
          :unavailable,
          :unreadable,
          :unsupported
        ] do
      test "#{problem}: RSA signs alone and the manifest says so", %{rsa: rsa} do
        cause!(unquote(problem))
        status = MlDsaKey.status()
        assert status == unquote(problem) or match?({unquote(problem), _reason}, status)

        log =
          capture_log([level: :warning], fn ->
            assert_rsa_alone(manifest(), rsa)
            manifest()
          end)

        # Once, and as a warning only where something is wrong.
        warnings = length(String.split(log, "manifests get an RSA signature alone")) - 1
        assert warnings == if(unquote(problem) in [:missing, :unsupported], do: 0, else: 1)
      end
    end

    test "a second problem is logged too, and either again after a reset" do
      cause!(:rejected)
      assert capture_log(fn -> manifest() end) =~ "changed outside Kiln"
      mount_ml_dsa!("not a key")
      assert capture_log(fn -> manifest() end) =~ "KILN_PROVENANCE_ML_DSA_KEY_FILE"
      assert capture_log(fn -> manifest() end) == ""

      Provenance.forget_stored_key()
      assert capture_log(fn -> manifest() end) =~ "KILN_PROVENANCE_ML_DSA_KEY_FILE"
    end
  end

  @tag :ml_dsa
  test "a problem that comes back after both signed is logged again" do
    {:ok, ml_dsa} = Signing.generate(:mldsa65)
    path = mount_ml_dsa!("not a key")
    assert capture_log(fn -> manifest() end) =~ "manifests get an RSA signature alone"
    assert capture_log(fn -> manifest() end) == ""

    File.write!(path, Signing.private_to_pem(ml_dsa))
    assert [_rsa, _ml_dsa] = manifest()["signed_with"]

    File.write!(path, "not a key")
    assert capture_log(fn -> manifest() end) =~ "manifests get an RSA signature alone"
  end

  test "ML-DSA-65 signing that fails after all leaves an RSA-only manifest", %{rsa: rsa} do
    public = public_only()

    # A key that resolves, and that `:crypto` refuses.
    broken = %{
      key_id: key_id(public),
      private_key: %Signing.PrivateKey{type: :mldsa65, secret: "short", public: public}
    }

    log =
      capture_log(fn ->
        KeyRegistry.with_cache(fn ->
          KeyRegistry.cached({MlDsaKey, :signing}, fn -> {:ok, broken} end)
          assert {:ok, ^broken} = MlDsaKey.fetch()
          assert_rsa_alone(manifest(), rsa)
        end)
      end)

    assert log =~ "Signing with ML-DSA-65 failed"
    refute log =~ "short"
  end

  describe "the RSA key" do
    test "missing or revoked means no manifest, whatever else could sign", %{rsa: rsa} do
      id = key_id(rsa)
      configure_keys!(revoked_key_ids: [id])
      assert {:error, {:revoked_key_id, ^id}} = Provenance.manifest_for(artifact(), @page)

      configure_keys!(signing_key: {:env, %{"var" => "KILN_TEST_UNSET_RSA"}})
      assert {:error, {:env_var_unset, _}} = Provenance.manifest_for(artifact(), @page)

      # Another kind of key is refused in the words it always was.
      configure_keys!(signing_key: {:env, %{"var" => "KILN_TEST_RSA_JUNK"}})
      on_exit(fn -> System.delete_env("KILN_TEST_RSA_JUNK") end)
      System.put_env("KILN_TEST_RSA_JUNK", "not a key")
      assert Provenance.manifest_for(artifact(), @page) == Signer.sign("payload")
    end

    # It loads, so only trying it shows that nothing will be signed.
    test "that loads and can't sign counts as missing", %{rsa: rsa} do
      {:env, %{"var" => var}} = Application.get_env(:kiln_cms, Provenance)[:signing_key]
      damaged = :public_key.pem_entry_encode(:RSAPrivateKey, put_elem(rsa.secret, 5, 4))
      assert Provenance.key_status() == :available

      System.put_env(var, :public_key.pem_encode([damaged]))
      assert {:error, :rsa_key_unusable} = Provenance.manifest_for(artifact(), @page)
      assert Provenance.key_status() == :missing
    end

    test "is resolved with its id once in a scope, and so is a failure", %{rsa: rsa} do
      {:env, %{"var" => var}} = Application.get_env(:kiln_cms, Provenance)[:signing_key]
      {:ok, other} = Signing.generate(:rsa)

      KeyRegistry.with_cache(fn ->
        Provenance.resolve_signing_keys()
        System.put_env(var, Signing.private_to_pem(other))
        # Signed by the key it names, and the one from before.
        assert {:ok, %{"signed_with" => [name]}} = Provenance.manifest_for(artifact(), @page)
        assert name == name("rsa-sha256", rsa)
        refute inspect(Process.get()) =~ inspect(rsa.secret)
      end)

      KeyRegistry.with_cache(fn ->
        System.delete_env(var)
        assert {:error, _unset} = Provenance.manifest_for(artifact(), @page)
        System.put_env(var, Signing.private_to_pem(other))
        assert {:error, _unset} = Provenance.manifest_for(artifact(), @page)
      end)

      assert {:ok, %{"signed_with" => [name]}} = Provenance.manifest_for(artifact(), @page)
      assert name == name("rsa-sha256", other)
    end
  end

  describe "a fire" do
    defp publish! do
      actor =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "msign-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      page =
        CMS.create_page!(%{title: "Signed", slug: "msign-#{System.unique_integer([:positive])}"},
          actor: actor
        )

      CMS.publish_page!(page, actor: actor)
      page
    end

    defp stored(page) do
      %{rows: rows} =
        Repo.query!(
          "SELECT body, manifest, manifest_key_ids FROM published_artifacts WHERE document_id = $1",
          [Ecto.UUID.dump!(page.id)]
        )

      rows
    end

    test "reads the ML-DSA-65 key once, before the first surface is written" do
      page = publish!()
      test_pid = self()
      handler = "manifest-signing-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:kiln_cms, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          # The queries this test's process makes, in order.
          if self() == test_pid, do: send(test_pid, {:query, query})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      record = CMS.get_page!(page.id, authorize?: false)
      {:ok, _artifacts} = KilnCMS.Firing.Engine.fire(record)
      :telemetry.detach(handler)

      steps =
        for query <- queries([]),
            step =
              (query =~ ~r/^SELECT.*"provenance_signing_keys"/s && :key) ||
                (query =~ ~r/^INSERT INTO "published_artifacts"/ && :surface),
            do: step

      assert [:key | surfaces] = steps
      assert length(surfaces) > 1
      assert Enum.uniq(surfaces) == [:surface]
    end

    defp queries(acc) do
      receive do
        {:query, query} -> queries([query | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    test "stores RSA-only manifests that verify, with no ML-DSA-65 key", %{rsa: rsa} do
      drain_oban()
      page = publish!()
      drain_oban()
      rows = stored(page)
      assert length(rows) > 1

      for [body, manifest, key_ids] <- rows do
        assert key_ids == [key_id(rsa)]
        assert manifest["signed_with"] == [name("rsa-sha256", rsa)]
        assert {:verified, _} = Provenance.verdict(%{manifest: manifest, body: body})
      end

      assert %{total: 1, signed: 1, verifiable: 1, both_signed: 0} =
               Provenance.coverage(page.org_id)

      require_both!(true)

      assert %{signed: 1, verifiable: 0, both_signed: 0, share: +0.0} =
               Provenance.coverage(page.org_id)
    end

    @tag :ml_dsa
    test "stores both signatures on every surface, and coverage counts them", %{rsa: rsa} do
      {:ok, ml_dsa} = Signing.generate(:mldsa65)
      store_pair!(ml_dsa)
      page = publish!()
      drain_oban()
      ids = [key_id(rsa), key_id(ml_dsa)]

      for both? <- [false, true] do
        require_both!(both?)

        for [body, manifest, key_ids] <- stored(page) do
          assert key_ids == ids
          assert {:verified, _} = Provenance.verdict(%{manifest: manifest, body: body})
        end

        assert %{total: 1, signed: 1, verifiable: 1, both_signed: 1, share: 1.0} =
                 Provenance.coverage(page.org_id)
      end

      # Counted while the RSA key is revoked, as the verdict has it.
      configure_keys!(revoked_key_ids: [key_id(rsa)])
      assert %{verifiable: 1, both_signed: 1} = Provenance.coverage(page.org_id)
    end

    @tag :ml_dsa
    test "a column left behind by a rollback misleads the count, not the manifests" do
      {:ok, ml_dsa} = Signing.generate(:mldsa65)
      store_pair!(ml_dsa)
      page = publish!()
      drain_oban()

      # What the release before does: a new manifest by RSA alone, and the
      # column as it was.
      Repo.query!(
        "UPDATE published_artifacts SET manifest = manifest #- '{signature,additional}' #- '{signed_with}'"
      )

      assert %{signed: 1, both_signed: 1} = Provenance.coverage(page.org_id)

      assert %{signed: 1, verifiable: 1, both_signed: 0} =
               Provenance.coverage(page.org_id, key_ids: :manifest)

      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
      Mix.Task.rerun("kiln.provenance.coverage", ["--org", page.org_id])
      assert_received {:mix_shell, :info, [printed]}
      assert printed =~ ~r/Verifiable: +1\n/
      assert printed =~ ~r/Both signatures: +0\n/
    end
  end

  describe "requiring both with no ML-DSA-65 key" do
    test "is a problem only when it is on and an RSA key signs", %{rsa: rsa} do
      assert Provenance.both_signatures_problem() == nil
      assert Provenance.both_signatures_report() == []
      assert Provenance.required_signatures() == ["rsa-sha256"]

      require_both!(true)
      assert Provenance.both_signatures_problem() == :missing
      assert Provenance.required_signatures() == ["rsa-sha256", "ml-dsa-65"]

      assert [{"provenance_both_signatures_impossible", message}] =
               Provenance.both_signatures_report()

      assert message =~ "KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES"
      assert message =~ MlDsaKey.describe(:missing)

      # Nothing is signed at all, which is reported by itself.
      configure_keys!(revoked_key_ids: [key_id(rsa)])
      assert Provenance.both_signatures_problem() == nil
      configure_keys!(revoked_key_ids: [], enabled: false)
      assert Provenance.both_signatures_problem() == nil
    end

    @tag :ml_dsa
    test "is none with a key" do
      require_both!(true)
      {:ok, ml_dsa} = Signing.generate(:mldsa65)
      store_pair!(ml_dsa)
      assert Provenance.both_signatures_problem() == nil
      Repo.delete_all(SigningKey)
      assert Provenance.both_signatures_problem() == :missing
    end
  end

  test "governance's one signature is the same with both required" do
    before = Signer.sign("payload")
    require_both!(true)
    assert Signer.sign("payload") == before
    {:ok, signature} = before
    assert {:ok, true} = Signer.verify("payload", signature)
  end
end
