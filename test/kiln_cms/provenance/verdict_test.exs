defmodule KilnCMS.Provenance.VerdictTest do
  @moduledoc "What a manifest's one or two signatures add up to (#3829)."
  # async: false: the provenance config is VM-global.
  use KilnCMS.DataCase, async: false

  import KilnCMS.Test.ProvenanceKeys

  alias KilnCMS.Keys.Signing
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.Canonical
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.Verdict

  @body %{"title" => "Trusted", "rating" => 4.5}
  @altered %{"title" => "Forged", "rating" => 4.5}

  setup do
    %{rsa: configure!()}
  end

  defp results({_status, %{"signatures" => signatures}}),
    do: Map.new(signatures, &{&1["alg"], &1["result"]})

  defp revoke!(keys), do: configure_keys!(revoked_key_ids: Enum.map(keys, &key_id/1))

  # Replace the mounted RSA key without registering the old one.
  defp forget_rsa! do
    {:ok, other} = Signing.generate(:rsa)
    var = "KILN_TEST_PROV_OTHER_#{System.unique_integer([:positive])}"
    System.put_env(var, Signing.private_to_pem(other))
    on_exit(fn -> System.delete_env(var) end)
    configure_keys!(signing_key: {:env, %{"var" => var}})
  end

  defp corrupt(manifest, path) do
    update_in(manifest, path, fn value ->
      <<first, rest::binary>> = Base.decode64!(value)
      Base.encode64(<<Bitwise.bxor(first, 1), rest::binary>>)
    end)
  end

  defp additional_value, do: ["signature", "additional", Access.at(0), "value"]

  # Off, then on.
  defp in_both_modes(fun) do
    for both? <- [false, true] do
      require_both!(both?)
      fun.()
    end
  end

  describe "a manifest with no signed_with" do
    test "is judged as it was before, errors included", %{rsa: rsa} do
      manifest = sign_rsa_only(rsa, @body)
      {:ok, stranger} = Signing.generate(:rsa)

      cases = [
        manifest,
        corrupt(manifest, ["signature", "value"]),
        put_in(manifest, ["claim", "signer"], "Someone else"),
        put_in(manifest, ["signature", "value"], "not base64!"),
        put_in(manifest, ["signature", "value"], ""),
        put_in(manifest, ["signature", "alg"], "something-else"),
        update_in(manifest, ["signature"], &Map.delete(&1, "key_id")),
        update_in(manifest, ["signature"], &Map.delete(&1, "value")),
        Map.delete(manifest, "signature"),
        Map.delete(manifest, "artifact"),
        sign_rsa_only(stranger, @body),
        %{}
      ]

      assert {:ok, %{"verified" => true}} = Provenance.verify(manifest, @body)

      for manifest <- cases, body <- [@body, @altered] do
        now =
          with {:ok, result} <- Provenance.verify(manifest, body),
               do: {:ok, Map.delete(result, "signatures")}

        assert now == verify_as_1_18_1(manifest, body)
      end

      revoke!([rsa])
      id = key_id(rsa)
      assert {:error, {:revoked_key_id, ^id}} = Provenance.verify(manifest, @body)
      assert Provenance.verify(manifest, @body) == verify_as_1_18_1(manifest, @body)
    end

    test "gains the outcome of its one signature", %{rsa: rsa} do
      manifest = sign_rsa_only(rsa, @body)
      id = key_id(rsa)

      assert {:verified, %{"signatures" => signatures}} =
               Provenance.verdict(%{manifest: manifest, body: @body})

      assert signatures == [%{"alg" => "rsa-sha256", "key_id" => id, "result" => "valid"}]

      forget_rsa!()

      assert {:unverifiable, %{"reason" => "unknown_key", "signatures" => [signature]}} =
               Provenance.verdict(%{manifest: manifest, body: @body})

      assert signature["result"] == "unknown_key"
    end

    test "but with additional signatures is tampered", %{rsa: rsa} do
      manifest = sign_rsa_only(rsa, @body)

      for additional <- [[], [entry(public_only(), "")], nil, "x"] do
        added = put_in(manifest, ["signature", "additional"], additional)
        assert {:tampered, _} = Provenance.verdict(%{manifest: added, body: @body})
      end
    end
  end

  describe "signed_with naming RSA only" do
    test "is verified by it, and tampered with a signature added or removed", %{rsa: rsa} do
      manifest = sign([rsa], @body)
      assert {:verified, result} = Provenance.verdict(%{manifest: manifest, body: @body})
      assert result["key_id"] == key_id(rsa)

      added = put_in(manifest, ["signature", "additional"], [entry(public_only(), "")])
      verdict = Provenance.verdict(%{manifest: added, body: @body})
      assert {:tampered, %{"verified" => false, "authentic" => false}} = verdict
      assert results(verdict) == %{"rsa-sha256" => "valid", "ml-dsa-65" => "unexpected"}

      assert {:tampered, _} =
               Provenance.verdict(%{manifest: Map.delete(manifest, "signed_with"), body: @body})
    end

    test "is unverifiable with its key unknown, unless the body changed", %{rsa: rsa} do
      manifest = sign([rsa], @body)
      forget_rsa!()

      id = key_id(rsa)
      assert {:error, {:unknown_key_id, ^id}} = Provenance.verify(manifest, @body)

      assert {:tampered, %{"unaltered" => false, "authentic" => nil, "verified" => false}} =
               Provenance.verdict(%{manifest: manifest, body: @altered})
    end
  end

  describe "both signatures" do
    @describetag :ml_dsa

    setup %{rsa: rsa} do
      {:ok, ml_dsa} = Signing.generate(:mldsa65)
      store!(ml_dsa.public)
      %{ml_dsa: ml_dsa, manifest: sign([rsa, ml_dsa], @body)}
    end

    test "valid is verified, by this release and the one before", ctx do
      verdict = Provenance.verdict(%{manifest: ctx.manifest, body: @body})
      assert {:verified, %{"verified" => true, "authentic" => true} = result} = verdict

      assert result["signatures"] == [
               %{"alg" => "rsa-sha256", "key_id" => key_id(ctx.rsa), "result" => "valid"},
               %{"alg" => "ml-dsa-65", "key_id" => key_id(ctx.ml_dsa), "result" => "valid"}
             ]

      assert {:ok, %{"verified" => true, "key_id" => id}} = verify_as_1_18_1(ctx.manifest, @body)
      assert id == key_id(ctx.rsa)
    end

    test "survive the database's JSON round trip", ctx do
      manifest = ctx.manifest |> Jason.encode!() |> Jason.decode!()
      assert {:verified, _} = Provenance.verdict(%{manifest: manifest, body: @body})
    end

    test "an altered body or claim is tampered", ctx do
      assert {:tampered, %{"unaltered" => false, "authentic" => true}} =
               Provenance.verdict(%{manifest: ctx.manifest, body: @altered})

      forged = put_in(ctx.manifest, ["claim", "signer"], "Someone else")
      verdict = Provenance.verdict(%{manifest: forged, body: @body})
      assert {:tampered, %{"unaltered" => true, "authentic" => false}} = verdict
      assert results(verdict) == %{"rsa-sha256" => "invalid", "ml-dsa-65" => "invalid"}
    end

    test "a stripped signature is tampered", ctx do
      for stripped <- [
            put_in(ctx.manifest, ["signature", "additional"], []),
            update_in(ctx.manifest, ["signature"], &Map.delete(&1, "additional"))
          ] do
        verdict = Provenance.verdict(%{manifest: stripped, body: @body})
        assert {:tampered, _} = verdict
        assert results(verdict) == %{"rsa-sha256" => "valid", "ml-dsa-65" => "missing"}
      end
    end

    test "either signature failing is tampered", ctx do
      for path <- [["signature", "value"], additional_value()] do
        assert {:tampered, _} =
                 Provenance.verdict(%{manifest: corrupt(ctx.manifest, path), body: @body})
      end

      for junk <- ["", "not base64!", Base.encode64("short")] do
        manifest = put_in(ctx.manifest, additional_value(), junk)
        verdict = Provenance.verdict(%{manifest: manifest, body: @body})
        assert {:tampered, _} = verdict
        assert results(verdict)["ml-dsa-65"] == "invalid"
      end
    end

    test "a signature by another key is tampered, though that key is ours", ctx do
      {:ok, other} = Signing.generate(:mldsa65)
      store!(other.public, %{status: :retired})
      payload = ctx.manifest |> Map.delete("signature") |> Canonical.encode()
      swapped = put_in(ctx.manifest, ["signature", "additional"], [entry(other, payload)])

      verdict = Provenance.verdict(%{manifest: swapped, body: @body})
      assert {:tampered, _} = verdict
      assert results(verdict)["ml-dsa-65"] == "key_mismatch"
    end

    test "the two in each other's place are tampered", ctx do
      %{"signature" => %{"additional" => [ml_dsa]} = rsa} = ctx.manifest
      swapped = Map.put(ml_dsa, "additional", [Map.delete(rsa, "additional")])

      assert {:tampered, nil} =
               Provenance.verdict(%{
                 manifest: Map.put(ctx.manifest, "signature", swapped),
                 body: @body
               })
    end

    test "signed_with is signed: reordering or dropping a name is tampered", ctx do
      [rsa, ml_dsa] = ctx.manifest["signed_with"]

      for names <- [[ml_dsa, rsa], [rsa]] do
        manifest = Map.put(ctx.manifest, "signed_with", names)
        verdict = Provenance.verdict(%{manifest: manifest, body: @body})
        assert {:tampered, _} = verdict
        assert results(verdict)["rsa-sha256"] == "invalid"
      end
    end

    test "valid is verified with both required as well", ctx do
      require_both!(true)

      assert {:verified, %{"verified" => true, "signatures" => [_rsa, _ml_dsa]}} =
               Provenance.verdict(%{manifest: ctx.manifest, body: @body})
    end

    test "a valid ML-DSA one beside a revoked RSA key is verified in both modes", ctx do
      revoke!([ctx.rsa])

      in_both_modes(fn ->
        verdict = Provenance.verdict(%{manifest: ctx.manifest, body: @body})
        assert {:verified, %{"authentic" => true}} = verdict
        assert results(verdict) == %{"rsa-sha256" => "revoked_key", "ml-dsa-65" => "valid"}
      end)
    end

    test "a valid ML-DSA one beside an unknown RSA key is unverifiable in both modes", ctx do
      forget_rsa!()
      id = key_id(ctx.rsa)

      in_both_modes(fn ->
        verdict = Provenance.verdict(%{manifest: ctx.manifest, body: @body})
        assert {:unverifiable, %{"reason" => "unknown_key"}} = verdict
        assert results(verdict) == %{"rsa-sha256" => "unknown_key", "ml-dsa-65" => "valid"}
        assert {:error, {:unknown_key_id, ^id}} = Provenance.verify(ctx.manifest, @body)
      end)
    end

    # The ML-DSA key signed this one: only the RSA key id is made up, so nothing
    # vouches for the RSA half.
    test "an invented RSA key id doesn't let the ML-DSA key vouch alone", ctx do
      {:ok, stranger} = Signing.generate(:rsa)
      manifest = sign([stranger, ctx.ml_dsa], @body)

      in_both_modes(fn ->
        assert {:unverifiable, %{"reason" => "unknown_key"}} =
                 Provenance.verdict(%{manifest: manifest, body: @body})
      end)
    end

    test "an altered body or a failing signature is tampered with both required", ctx do
      require_both!(true)

      assert {:tampered, %{"unaltered" => false, "authentic" => true}} =
               Provenance.verdict(%{manifest: ctx.manifest, body: @altered})

      for path <- [["signature", "value"], additional_value()] do
        assert {:tampered, %{"authentic" => false}} =
                 Provenance.verdict(%{manifest: corrupt(ctx.manifest, path), body: @body})
      end

      # Nor does revoking the RSA key hide a changed body.
      revoke!([ctx.rsa])

      assert {:tampered, %{"unaltered" => false}} =
               Provenance.verdict(%{manifest: ctx.manifest, body: @altered})
    end

    test "a valid RSA signature is not, with the ML-DSA key revoked or unknown", ctx do
      revoke!([ctx.ml_dsa])
      id = key_id(ctx.ml_dsa)
      verdict = Provenance.verdict(%{manifest: ctx.manifest, body: @body})
      assert {:unverifiable, %{"reason" => "revoked_key"}} = verdict
      assert results(verdict) == %{"rsa-sha256" => "valid", "ml-dsa-65" => "revoked_key"}
      assert {:error, {:revoked_key_id, ^id}} = Provenance.verify(ctx.manifest, @body)

      configure_keys!(revoked_key_ids: [])
      KilnCMS.Repo.delete_all(KilnCMS.Provenance.SigningKey)

      assert {:unverifiable, %{"reason" => "unknown_key"}} =
               Provenance.verdict(%{manifest: ctx.manifest, body: @body})

      # Registering its public half brings it back, as for an RSA key.
      configure_keys!(retired_keys: [Signing.public_to_pem(ctx.ml_dsa.public)])
      assert {:verified, _} = Provenance.verdict(%{manifest: ctx.manifest, body: @body})
    end

    test "with both keys revoked is unverifiable", ctx do
      revoke!([ctx.rsa, ctx.ml_dsa])

      assert {:unverifiable, %{"reason" => "revoked_key"}} =
               Provenance.verdict(%{manifest: ctx.manifest, body: @body})
    end
  end

  # Decided by what this runtime can do, so it runs, and means something, in
  # every CI job: only `ml_kem`'s image has ML-DSA-65.
  test "a false ML-DSA signature is caught where it can be checked, and only there", %{rsa: rsa} do
    public = public_only()
    store!(public)
    verdict = Provenance.verdict(%{manifest: sign([rsa, public], @body), body: @body})

    if Signing.can_verify?(:mldsa65) do
      assert {:tampered, _} = verdict
      assert results(verdict)["ml-dsa-65"] == "invalid"
    else
      assert {:verified, _} = verdict
      assert results(verdict)["ml-dsa-65"] == "not_checked"

      require_both!(true)
      manifest = sign([rsa, public], @body)
      verdict = Provenance.verdict(%{manifest: manifest, body: @body})
      assert {:unverifiable, %{"reason" => "signature_not_checked"}} = verdict
      assert results(verdict)["ml-dsa-65"] == "not_checked"
      assert {:error, :signature_not_checked} = Provenance.verify(manifest, @body)
      assert {:tampered, _} = Provenance.verdict(%{manifest: manifest, body: @altered})
    end
  end

  describe "RSA alone, with both signatures required" do
    setup %{rsa: rsa} do
      require_both!(true)
      %{manifests: [sign_rsa_only(rsa, @body), sign([rsa], @body)]}
    end

    test "is unverifiable, and says which signature is not there", ctx do
      for manifest <- ctx.manifests do
        assert {:unverifiable, %{"reason" => "signature_required", "signatures" => signatures}} =
                 Provenance.verdict(%{manifest: manifest, body: @body})

        assert signatures == [
                 %{"alg" => "rsa-sha256", "key_id" => key_id(ctx.rsa), "result" => "valid"},
                 %{"alg" => "ml-dsa-65", "key_id" => nil, "result" => "not_signed"}
               ]

        assert {:error, :signature_required} = Provenance.verify(manifest, @body)
      end
    end

    test "is tampered with the body altered or the signature failing", ctx do
      for manifest <- ctx.manifests do
        assert {:tampered, %{"unaltered" => false, "authentic" => nil, "verified" => false}} =
                 Provenance.verdict(%{manifest: manifest, body: @altered})

        verdict =
          Provenance.verdict(%{
            manifest: corrupt(manifest, ["signature", "value"]),
            body: @body
          })

        assert {:tampered, %{"authentic" => false}} = verdict
        assert results(verdict) == %{"rsa-sha256" => "invalid"}
      end
    end

    # The key is the thing to fix first, so it is the reason given.
    test "names a revoked or unknown key before the missing signature", ctx do
      forget_rsa!()

      for manifest <- ctx.manifests do
        verdict = Provenance.verdict(%{manifest: manifest, body: @body})
        assert {:unverifiable, %{"reason" => "unknown_key"}} = verdict
        assert results(verdict) == %{"rsa-sha256" => "unknown_key"}
      end

      revoke!([ctx.rsa])

      for manifest <- ctx.manifests do
        assert {:unverifiable, %{"reason" => "revoked_key"}} =
                 Provenance.verdict(%{manifest: manifest, body: @body})
      end
    end

    test "is not made up for by an algorithm this release doesn't know", ctx do
      manifest = sign_with_unknown(ctx.rsa, [])
      verdict = Provenance.verdict(%{manifest: manifest, body: @body})
      assert {:unverifiable, %{"reason" => "signature_required"}} = verdict
      assert results(verdict)["slh-dsa-128s"] == "not_checked"
    end
  end

  defp sign_with_unknown(rsa, additional) do
    unknown = %{"alg" => "slh-dsa-128s", "key_id" => "sha256:future"}

    unsigned =
      @body
      |> unsigned()
      |> Map.put("signed_with", [Map.take(entry(rsa, ""), ["alg", "key_id"]), unknown])

    signature =
      rsa |> entry(Canonical.encode(unsigned)) |> Map.put("additional", additional)

    Map.put(unsigned, "signature", signature)
  end

  describe "an algorithm this release doesn't know" do
    test "is not checked and doesn't decide", %{rsa: rsa} do
      for entry <- [%{"value" => "…"}, %{"value" => %{"a" => 1}}, %{}] do
        entry = Map.merge(%{"alg" => "slh-dsa-128s", "key_id" => "sha256:future"}, entry)
        manifest = sign_with_unknown(rsa, [entry])
        verdict = Provenance.verdict(%{manifest: manifest, body: @body})
        assert {:verified, _} = verdict
        assert results(verdict)["slh-dsa-128s"] == "not_checked"
      end

      # Nor does its absence.
      manifest = sign_with_unknown(rsa, [])
      assert {:verified, _} = Provenance.verdict(%{manifest: manifest, body: @body})

      revoke!([rsa])

      assert {:unverifiable, %{"reason" => "revoked_key"}} =
               Provenance.verdict(%{manifest: manifest, body: @body})
    end

    test "is tampered when signed_with doesn't name it", %{rsa: rsa} do
      entry = %{"alg" => "slh-dsa-128s", "key_id" => "k", "value" => "v"}
      manifest = put_in(sign([rsa], @body), ["signature", "additional"], [entry])
      assert {:tampered, _} = Provenance.verdict(%{manifest: manifest, body: @body})
    end
  end

  test "malformed input is tampered and never raises", %{rsa: rsa} do
    # Signed over whatever `signed_with` holds, so only its shape is at fault.
    signed = fn signed_with ->
      unsigned = @body |> unsigned() |> Map.put("signed_with", signed_with)
      Map.put(unsigned, "signature", entry(rsa, Canonical.encode(unsigned)))
    end

    name = Map.take(entry(rsa, ""), ["alg", "key_id"])
    ml_dsa = entry(public_only(), "")
    ml_dsa_name = Map.take(ml_dsa, ["alg", "key_id"])
    junk = [nil, true, 1, 1.5, "x", [], %{}, [nil], [1], ["rsa-sha256"], [[]], [%{}]]

    # The control: the same construction, well formed.
    assert {:verified, _} = Provenance.verdict(%{manifest: signed.([name]), body: @body})

    names =
      junk ++
        [
          [ml_dsa_name],
          [name, name],
          [name, ml_dsa_name, ml_dsa_name],
          [name, "ml-dsa-65"],
          [%{name | "key_id" => 1}],
          [%{name | "alg" => nil}]
        ]

    for signed_with <- names do
      assert {:tampered, nil} = Provenance.verdict(%{manifest: signed.(signed_with), body: @body})
      assert {:error, :malformed_manifest} = Provenance.verify(signed.(signed_with), @body)
    end

    good = sign([rsa], @body)
    twice = [ml_dsa, ml_dsa]
    rsa_again = [entry(rsa, "")]
    no_value = [Map.delete(ml_dsa, "value")]

    for additional <- (junk -- [[]]) ++ [twice, rsa_again, no_value, [%{ml_dsa | "value" => 1}]] do
      manifest = put_in(good, ["signature", "additional"], additional)
      assert {:tampered, nil} = Provenance.verdict(%{manifest: manifest, body: @body})
    end

    for value <- junk do
      for manifest <- [
            Map.put(good, "signature", value),
            put_in(good, ["signature", "value"], value),
            put_in(good, ["signature", "key_id"], value),
            put_in(good, ["signature", "alg"], value),
            Map.put(good, "artifact", value),
            put_in(good, ["artifact", "hash"], value)
          ] do
        assert {:tampered, _} = Provenance.verdict(%{manifest: manifest, body: @body})

        # The same mistakes in the older shape, which some of them raised in.
        old = Map.delete(manifest, "signed_with")
        assert {status, _} = Provenance.verdict(%{manifest: old, body: @body})
        assert status in [:tampered, :unverifiable]
      end

      assert {:tampered, nil} = Provenance.verdict(%{manifest: value || %{}, body: @body})
    end
  end

  describe "rank/2" do
    # {RSA's outcome, ML-DSA-65's (nil: not named), the verdict, and the one with
    # both signatures required where that differs}
    @table [
      {"valid", nil, :verified, :unverifiable},
      {"valid", "valid", :verified},
      {"valid", "not_checked", :verified, :unverifiable},
      {"valid", "unknown_key", :unverifiable},
      {"valid", "revoked_key", :unverifiable},
      {"valid", "key_unavailable", :unverifiable},
      {"valid", "invalid", :tampered},
      {"valid", "missing", :tampered},
      {"valid", "unexpected", :tampered},
      {"valid", "key_mismatch", :tampered},
      {"unknown_key", nil, :unverifiable},
      {"unknown_key", "valid", :unverifiable},
      {"unknown_key", "not_checked", :unverifiable},
      {"unknown_key", "unknown_key", :unverifiable},
      {"unknown_key", "revoked_key", :unverifiable},
      {"unknown_key", "key_unavailable", :unverifiable},
      {"unknown_key", "invalid", :tampered},
      {"revoked_key", nil, :unverifiable},
      {"revoked_key", "valid", :verified},
      {"revoked_key", "not_checked", :unverifiable},
      {"revoked_key", "unknown_key", :unverifiable},
      {"revoked_key", "revoked_key", :unverifiable},
      {"revoked_key", "key_unavailable", :unverifiable},
      {"revoked_key", "invalid", :tampered},
      {"revoked_key", "missing", :tampered},
      {"invalid", nil, :tampered},
      {"invalid", "valid", :tampered},
      {"invalid", "not_checked", :tampered},
      {"invalid", "unknown_key", :tampered},
      {"missing", "valid", :tampered},
      {"key_mismatch", "valid", :tampered}
    ]

    test "gives every row of the table, whatever an unknown algorithm says" do
      for row <- @table, unknown <- [[], [{"slh-dsa-128s", "not_checked"}]] do
        {rsa, ml_dsa, off, on} =
          with {rsa, ml_dsa, same} <- row, do: {rsa, ml_dsa, same, same}

        signatures =
          for {alg, result} <- [{"rsa-sha256", rsa}, {"ml-dsa-65", ml_dsa} | unknown],
              result,
              do: %{"alg" => alg, "key_id" => "k", "result" => result}

        assert Verdict.rank(signatures, false) == off, "#{rsa} and #{inspect(ml_dsa)}, off"
        assert Verdict.rank(signatures, true) == on, "#{rsa} and #{inspect(ml_dsa)}, on"
      end
    end
  end

  test "verifiable?/2 follows the same rules from key ids alone", %{rsa: rsa} do
    public = public_only()
    [rsa_id, ml_dsa_id] = Enum.map([rsa, public], &key_id/1)
    # What a sound ML-DSA signature proves here, by itself.
    checks? = Signing.can_verify?(:mldsa65)

    assert Verdict.verifiable?([rsa_id])
    refute Verdict.verifiable?([rsa_id, ml_dsa_id])
    refute Verdict.verifiable?(["sha256:gone"])
    refute Verdict.verifiable?([nil])
    refute Verdict.verifiable?([rsa_id, nil])
    refute Verdict.verifiable?([])

    store!(public)
    assert Verdict.verifiable?([rsa_id, ml_dsa_id])
    refute Verdict.verifiable?(["sha256:gone", ml_dsa_id])

    # With both required, by the argument or by the setting.
    refute Verdict.verifiable?([rsa_id], true)
    assert Verdict.verifiable?([rsa_id, ml_dsa_id], true) == checks?
    require_both!(true)
    refute Verdict.verifiable?([rsa_id])
    assert Verdict.verifiable?([rsa_id], false)
    assert Verdict.verifiable?([rsa_id, ml_dsa_id]) == checks?
    require_both!(false)

    revoke!([rsa])
    refute Verdict.verifiable?([rsa_id])
    assert Verdict.verifiable?([rsa_id, ml_dsa_id]) == checks?

    revoke!([public])
    refute Verdict.verifiable?([rsa_id, ml_dsa_id])
    assert KeyRegistry.additional() == []
  end
end
