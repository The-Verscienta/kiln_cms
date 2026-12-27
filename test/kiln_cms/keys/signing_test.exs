defmodule KilnCMS.Keys.SigningTest do
  @moduledoc """
  Typed signing keys (#3828). The ML-DSA-65 files are RFC 9881's own examples:
  one key in each of the forms a file can hold it.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Keys
  alias KilnCMS.Keys.Signing

  @rfc "test/support/fixtures/rfc9881_ml_dsa_65.json" |> File.read!() |> Jason.decode!()

  @encrypted_pkcs8 """
  -----BEGIN ENCRYPTED PRIVATE KEY-----
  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
  -----END ENCRYPTED PRIVATE KEY-----
  """

  describe "RSA" do
    test "signs, verifies and round-trips through its PEMs" do
      {:ok, key} = Signing.generate(:rsa)
      assert {:ok, ^key} = key |> Signing.private_to_pem() |> Signing.private_from_pem()
      assert_works(key, "rsa-sha256")
    end

    test "is the same key, signature and id as the RSA-only functions give" do
      pem = Keys.generate_rsa_pem()
      {:ok, key} = Signing.private_from_pem(pem)
      {:ok, record} = Keys.rsa_private_key(pem)

      assert Signing.sign(key, "payload") == {:ok, :public_key.sign("payload", :sha256, record)}
      assert Signing.spki_b64(key.public) == Keys.rsa_public_key_der_b64(record)
      assert Signing.public_to_pem(key.public) == Keys.rsa_public_key_pem(record)
      assert Signing.public_from_pem(pem) == {:ok, key.public}
    end

    test "in PKCS#8 is refused, as for DKIM" do
      {:ok, record} = Keys.rsa_private_key(Keys.generate_rsa_pem())

      assert {:error, :pkcs8_unsupported} =
               Signing.private_from_pem(pem(:PrivateKeyInfo, record))
    end
  end

  describe "a damaged RSA key" do
    test "is refused when it is read, and signing with one is an error" do
      {:ok, key} = Signing.generate(:rsa)

      # The public exponent, then the first prime (with its half of the CRT).
      for {index, value} <- [{3, 3}, {5, 4}] do
        damaged = put_elem(key.secret, index, value)

        assert {:error, :rsa_key_unusable} =
                 Signing.private_from_pem(pem(:RSAPrivateKey, damaged))
      end

      broken = %{key | secret: put_elem(key.secret, 2, 0)}
      assert {:error, :rsa_key_unusable} = Signing.sign(broken, "payload")
    end

    test "or an RSA-PSS public key, which may not sign this way, is refused" do
      {:ok, key} = Signing.generate(:rsa)
      der = der(Signing.public_to_pem(key.public))
      # rsaEncryption's last OID byte is 1, id-RSASSA-PSS's is 10.
      oid = <<0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01>>
      pss = :binary.replace(der, oid <> <<1>>, oid <> <<10>>)
      refute pss == der
      assert {:error, _refused} = Signing.public_from_pem(armor("PUBLIC KEY", pss))
    end
  end

  describe "ML-DSA-65" do
    @describetag :ml_dsa

    test "signs, verifies and round-trips through its PEMs" do
      {:ok, key} = Signing.generate(:mldsa65)
      assert {:ok, ^key} = key |> Signing.private_to_pem() |> Signing.private_from_pem()
      assert_works(key, "ml-dsa-65")
      assert {:ok, signature} = Signing.sign(key, "payload")
      assert byte_size(signature) == 3309
    end

    test "reads RFC 9881's seed, and seed with expanded key, as its public key" do
      {:ok, public} = Signing.public_from_pem(@rfc["public"])

      for form <- ["seed", "both"] do
        assert {:ok, %{type: :mldsa65, public: ^public} = key} =
                 Signing.private_from_pem(@rfc[form])

        assert Signing.public_from_pem(@rfc[form]) == {:ok, public}
        # Written back as the seed alone, byte for byte the RFC's file.
        assert der(Signing.private_to_pem(key)) == der(@rfc["seed"])
      end

      assert der(Signing.public_to_pem(public)) == der(@rfc["public"])
      assert Base.decode64!(Signing.spki_b64(public)) == der(@rfc["public"])
    end

    test "with the expanded key alone is refused" do
      assert {:error, :ml_dsa_seed_missing} = Signing.private_from_pem(@rfc["expanded"])
      assert {:error, :ml_dsa_seed_missing} = Signing.public_from_pem(@rfc["expanded"])
    end

    test "whose seed and expanded key disagree is refused" do
      {:"ML-DSAPrivateKey", :mldsa65, _seed, expanded} = record(@rfc["both"])
      other = {:"ML-DSAPrivateKey", :mldsa65, :crypto.strong_rand_bytes(32), expanded}

      assert {:error, :ml_dsa_key_mismatch} =
               Signing.private_from_pem(pem(:PrivateKeyInfo, other))
    end

    test "of another size, or with a public key of the wrong length, is refused" do
      for type <- [:mldsa44, :mldsa87] do
        private = {:"ML-DSAPrivateKey", type, :crypto.strong_rand_bytes(32), <<>>}
        {public, _private} = :public_key.generate_key(type)

        assert {:error, :ml_dsa_size_unsupported} =
                 Signing.private_from_pem(pem(:PrivateKeyInfo, private))

        assert {:error, :ml_dsa_size_unsupported} =
                 Signing.public_from_pem(pem(:SubjectPublicKeyInfo, public))
      end

      short = {:"ML-DSAPublicKey", :mldsa65, "short"}
      assert {:error, :invalid_pem} = Signing.public_from_pem(pem(:SubjectPublicKeyInfo, short))
    end

    test "carrying its public key too (PKCS#8 version 2) is refused" do
      {:"ML-DSAPrivateKey", :mldsa65, seed, <<>>} = record(@rfc["seed"])
      {:ok, {:mldsa65, public}} = Signing.public_from_pem(@rfc["public"])
      # OneAsymmetricKey: version 1, id-ml-dsa-65, the seed as [0], then the
      # public key as [1].
      algorithm = <<0x30, 0x0B, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x03, 0x12>>
      private = <<0x04, 0x22, 0x80, 0x20>> <> seed
      bits = <<0x81, 0x82, byte_size(public) + 1::16, 0x00>> <> public
      body = <<0x02, 0x01, 0x01>> <> algorithm <> private <> bits
      der = <<0x30, 0x82, byte_size(body)::16>> <> body

      assert {:error, :pkcs8_v2_unsupported} = Signing.private_from_pem(armor("PRIVATE KEY", der))
    end

    test "a signature of the wrong length is a wrong signature, not an error" do
      {:ok, key} = Signing.generate(:mldsa65)
      assert {:ok, false} = Signing.verify(key.public, "payload", "short")
    end

    test "verifies a signature Kiln did not make, and OTP verifies Kiln's" do
      {:ok, {:mldsa65, bytes} = public} = Signing.public_from_pem(@rfc["public"])
      signed = Base.decode64!(@rfc["signed"])
      assert {:ok, true} = Signing.verify(public, signed, Base.decode64!(@rfc["signature"]))

      {:ok, key} = Signing.private_from_pem(@rfc["seed"])
      {:ok, signature} = Signing.sign(key, "payload")
      assert :crypto.verify(:mldsa65, :none, "payload", signature, bytes)
    end

    test "a public file with parameters the standard forbids is refused" do
      <<0x30, 0x82, size::16, 0x30, 0x0B, oid::binary-size(11), rest::binary>> =
        der(@rfc["public"])

      with_null = <<0x30, 0x82, size + 2::16, 0x30, 0x0D>> <> oid <> <<0x05, 0x00>> <> rest
      assert {:error, _refused} = Signing.public_from_pem(armor("PUBLIC KEY", with_null))
    end

    test "is refused where only RSA will do: DKIM, provenance and federation" do
      for form <- ["seed", "both"] do
        assert {:error, :pkcs8_unsupported} = Keys.rsa_private_key(@rfc[form])
        assert {:error, :pkcs8_unsupported} = Keys.validate_private_key_pem(@rfc[form])
      end

      assert {:error, :not_an_rsa_public_key} = Keys.rsa_public_key_from_pem(@rfc["public"])
    end
  end

  test "a key of one type never verifies the other's signature" do
    {:ok, rsa} = Signing.generate(:rsa)
    {:ok, signature} = Signing.sign(rsa, "payload")

    assert {:ok, false} =
             Signing.verify({:mldsa65, <<0::size(1952)-unit(8)>>}, "payload", signature)

    assert {:ok, false} = Signing.verify(rsa.public, "payload", <<0::size(3309)-unit(8)>>)
  end

  test "garbage, other key types and encrypted files are refused" do
    ec = :public_key.generate_key({:namedCurve, :secp256r1})

    assert {:error, :invalid_pem} = Signing.private_from_pem("not a key")
    assert {:error, :invalid_pem} = Signing.public_from_pem("not a key")
    assert {:error, :invalid_pem} = Signing.private_from_pem(armor("PRIVATE KEY", "junk"))
    assert {:error, :invalid_pem} = Signing.public_from_pem(armor("PUBLIC KEY", "junk"))

    assert {:error, :unsupported_key_type} = Signing.private_from_pem(pem(:PrivateKeyInfo, ec))

    for pem <- encrypted_pems() do
      assert {:error, :encrypted_key_unsupported} = Signing.private_from_pem(pem)
      assert {:error, :encrypted_key_unsupported} = Signing.public_from_pem(pem)
    end
  end

  test "neither inspecting a key nor a refusal shows any of it" do
    {:ok, rsa} = Signing.generate(:rsa)
    refute inspect(rsa) =~ to_string(elem(rsa.secret, 4))
    assert inspect(rsa) =~ "type: :rsa"

    marker = "MARKER-IN-THE-KEY"

    for pem <- [@rfc["expanded"], armor("PRIVATE KEY", marker), marker] do
      assert {:error, reason} = Signing.private_from_pem(pem)
      assert is_atom(reason)
      refute Keys.describe_error(reason) =~ marker
    end
  end

  test "every refusal has a sentence for an operator" do
    for reason <- [
          :pkcs8_v2_unsupported,
          :encrypted_key_unsupported,
          :unsupported_key_type,
          :rsa_key_unusable,
          :ml_dsa_size_unsupported,
          :ml_dsa_seed_missing,
          :ml_dsa_key_mismatch,
          :ml_dsa_unavailable
        ] do
      refute Keys.describe_error(reason) =~ "key source error"
    end
  end

  defp assert_works(key, alg) do
    assert Signing.alg(key) == alg
    assert Signing.alg(key.public) == alg
    assert {:ok, public} = key.public |> Signing.public_to_pem() |> Signing.public_from_pem()
    assert public == key.public

    assert {:ok, signature} = Signing.sign(key, "payload")
    assert {:ok, true} = Signing.verify(public, "payload", signature)
    assert {:ok, false} = Signing.verify(public, "Payload", signature)

    <<first, rest::binary>> = signature

    assert {:ok, false} =
             Signing.verify(public, "payload", <<Bitwise.bxor(first, 1), rest::binary>>)

    {:ok, other} = Signing.generate(key.type)
    assert {:ok, false} = Signing.verify(other.public, "payload", signature)
  end

  defp record(pem), do: pem |> :public_key.pem_decode() |> hd() |> :public_key.pem_entry_decode()
  defp der(pem), do: pem |> :public_key.pem_decode() |> hd() |> elem(1)
  defp pem(type, record), do: :public_key.pem_encode([:public_key.pem_entry_encode(type, record)])

  defp armor(label, der),
    do: "-----BEGIN #{label}-----\n#{Base.encode64(der)}\n-----END #{label}-----\n"

  # OpenSSL's older form, and PKCS#8's (`openssl pkcs8 -topk8` of a throwaway key).
  defp encrypted_pems do
    {:ok, record} = Keys.rsa_private_key(Keys.generate_rsa_pem())
    cipher = {~c"AES-256-CBC", :crypto.strong_rand_bytes(16)}
    entry = :public_key.pem_entry_encode(:RSAPrivateKey, record, {cipher, ~c"passphrase"})

    # The last one's cipher is unknown to OTP, which raises on it.
    [:public_key.pem_encode([entry]), @encrypted_pkcs8, armor("ENCRYPTED PRIVATE KEY", "junk")]
  end
end
