defmodule KilnCMS.Accounts.OperatorSso.MlDsaJwtTest do
  @moduledoc """
  The ML-DSA-65 JWT adapter (#4002): RFC 9964's own example verifies, and each
  key, header and signature it can't use is refused with its own reason, never
  with an exception.

  Only `:ml_dsa` tests check a real signature. The refusals before that point
  run on any `:crypto`; each differs from `token/1` and `@jwk` in one part, and
  the tagged control shows those two are otherwise acceptable.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts.OperatorSso.MlDsaJwt
  alias KilnCMS.SiteSsoFixtures, as: F

  @vector "test/support/fixtures/rfc9964_ml_dsa_65.json" |> File.read!() |> JSON.decode!()

  # The right shape and length, and nobody's key.
  @jwk %{
    "kty" => "AKP",
    "alg" => "ML-DSA-65",
    "kid" => "k",
    "use" => "sig",
    "pub" => Base.url_encode64(<<0::size(1952 * 8)>>, padding: false)
  }

  defp encode(map), do: map |> JSON.encode!() |> Base.url_encode64(padding: false)

  defp token(header \\ %{"alg" => "ML-DSA-65", "kid" => "k"}, signature_bytes \\ 3309) do
    signature = Base.url_encode64(<<0::size(signature_bytes * 8)>>, padding: false)
    Enum.join([encode(header), encode(%{"sub" => "s"}), signature], ".")
  end

  # The refusal's reason, having checked that the log says why and nothing else.
  defp refused(token, jwk) do
    {result, log} = with_log(fn -> MlDsaJwt.verify(token, jwk, []) end)
    assert {:error, reason} = result
    assert log =~ "Operator SSO refused an ID token: "
    refute log =~ @jwk["pub"]
    if is_binary(token) and token != "", do: refute(log =~ token)
    {reason, log}
  end

  describe "RFC 9964's ML-DSA-65 example" do
    defp check_vector(input, jwk \\ @vector["jwk"]) do
      signature = Base.url_decode64!(@vector["signature"], padding: false)
      MlDsaJwt.verify_signature(input, signature, jwk)
    end

    @tag :ml_dsa
    test "verifies, and not over another payload" do
      input = @vector["protected"] <> "." <> @vector["payload"]

      assert check_vector(input) == {:ok, true}
      assert check_vector(input <> "A") == {:ok, false}
    end

    test "is stored without the private key" do
      refute Map.has_key?(@vector["jwk"], "priv")
    end

    test "is not an ID token: its payload is no JSON object" do
      token = Enum.join([@vector["protected"], @vector["payload"], @vector["signature"]], ".")
      assert {:payload_encoding, _log} = refused(token, @vector["jwk"])
    end
  end

  describe "verify/3 with a real signature" do
    @describetag :ml_dsa

    setup do
      %{key: F.ml_dsa_signing_key()}
    end

    test "returns what Assent's own adapter does", %{key: key} do
      token = F.id_token(key, %{"sub" => "s"}, alg: "ML-DSA-65")

      assert {:ok, jwt} = MlDsaJwt.verify(token, key.public, [])
      assert Map.keys(jwt) |> Enum.sort() == [:claims, :header, :signature, :verified?]
      assert jwt.verified? == true
      assert jwt.header == %{"alg" => "ML-DSA-65", "kid" => key.kid}
      assert jwt.claims["sub"] == "s"
      assert byte_size(jwt.signature) == 3309
    end

    test "`use` and `key_ops` may be absent, or allow verifying", %{key: key} do
      token = F.id_token(key, %{}, alg: "ML-DSA-65")
      bare = Map.delete(key.public, "use")

      for jwk <- [bare, Map.put(bare, "key_ops", ["verify"])] do
        assert {:ok, %{verified?: true}} = MlDsaJwt.verify(token, jwk, [])
      end
    end

    test "another key's signature does not verify", %{key: key} do
      token = F.id_token(F.ml_dsa_signing_key(), %{}, alg: "ML-DSA-65")

      {result, log} = with_log(fn -> MlDsaJwt.verify(token, key.public, []) end)
      assert {:ok, %{verified?: false}} = result
      assert log =~ "the signature does not match"
    end

    test "a well-formed key that is nobody's gives a plain no" do
      assert {:ok, %{verified?: false}} =
               with_log(fn -> MlDsaJwt.verify(token(), @jwk, []) end) |> elem(0)
    end
  end

  describe "a key it can't use" do
    for {name, change, reason, sentence} <- [
          {"kty RSA", %{"kty" => "RSA"}, :jwk_kty, "JWK kty is not AKP"},
          {"kty absent", %{"kty" => :absent}, :jwk_kty, "JWK kty is not AKP"},
          {"another ML-DSA alg", %{"alg" => "ML-DSA-87"}, :jwk_alg, "JWK alg is not ML-DSA-65"},
          {"alg absent", %{"alg" => :absent}, :jwk_alg, "JWK alg is not ML-DSA-65"},
          {"a private key", %{"priv" => "c2VlZA"}, :jwk_private, "contains a private key"},
          {"use enc", %{"use" => "enc"}, :jwk_use, "JWK use is not sig"},
          {"use null", %{"use" => nil}, :jwk_use, "JWK use is not sig"},
          {"key_ops sign", %{"key_ops" => ["sign"]}, :jwk_key_ops, "does not include verify"},
          {"key_ops empty", %{"key_ops" => []}, :jwk_key_ops, "does not include verify"},
          {"key_ops a string", %{"key_ops" => "verify"}, :jwk_key_ops, "does not include verify"},
          {"pub absent", %{"pub" => :absent}, :jwk_pub_encoding, "missing or not base64url"},
          {"pub a number", %{"pub" => 1}, :jwk_pub_encoding, "missing or not base64url"},
          {"pub not base64url", %{"pub" => "a+/="}, :jwk_pub_encoding, "not base64url"},
          {"pub empty", %{"pub" => ""}, :jwk_pub_length, "JWK pub is not 1952 bytes"},
          {"pub one byte short",
           %{"pub" => Base.url_encode64(<<0::size(1951 * 8)>>, padding: false)}, :jwk_pub_length,
           "JWK pub is not 1952 bytes"},
          {"pub one byte long",
           %{"pub" => Base.url_encode64(<<0::size(1953 * 8)>>, padding: false)}, :jwk_pub_length,
           "JWK pub is not 1952 bytes"}
        ] do
      test name do
        jwk =
          @jwk
          |> Map.merge(unquote(Macro.escape(change)))
          |> Map.reject(fn {_field, value} -> value == :absent end)

        assert {unquote(reason), log} = refused(token(), jwk)
        assert log =~ unquote(sentence)
      end
    end

    test "or that isn't a JWK at all" do
      for not_a_jwk <- [nil, "client-secret", [], 1] do
        assert {:jwk_format, _log} = refused(token(), not_a_jwk)
      end
    end
  end

  describe "a token it can't use" do
    test "names another algorithm, or none" do
      for alg <- ["RS256", "HS256", "none", "ML-DSA-44", "ml-dsa-65", nil, 1] do
        assert {:header_alg, _log} = refused(token(%{"alg" => alg}), @jwk)
      end

      assert {:header_alg, _log} = refused(token(%{}), @jwk)
    end

    test "carries crit" do
      for crit <- [["b64"], [], nil] do
        header = %{"alg" => "ML-DSA-65", "crit" => crit}
        assert {:header_crit, _log} = refused(token(header), @jwk)
      end
    end

    test "has a signature of another length" do
      for bytes <- [0, 3308, 3310] do
        assert {:signature_length, log} =
                 refused(token(%{"alg" => "ML-DSA-65"}, bytes), @jwk)

        assert log =~ "the signature is not 3309 bytes"
      end
    end

    test "is malformed" do
      [header, payload, signature] = String.split(token(), ".")
      list = Base.url_encode64("[]", padding: false)

      for {token, reason} <- [
            {"", :token_format},
            {"a.b", :token_format},
            {"a.b.c.d", :token_format},
            {nil, :token_format},
            {%{}, :token_format},
            {"!.#{payload}.#{signature}", :header_encoding},
            {"#{list}.#{payload}.#{signature}", :header_encoding},
            {"#{header}.!.#{signature}", :payload_encoding},
            {"#{header}.#{list}.#{signature}", :payload_encoding},
            {"#{header}.#{Base.url_encode64(<<255>>)}.#{signature}", :payload_encoding},
            {"#{header}.#{payload}.!", :signature_encoding}
          ] do
        assert {^reason, _log} = refused(token, @jwk)
      end
    end
  end

  test "sign/4 is Assent's own" do
    opts = [json_library: JSON]
    claims = %{"sub" => "s"}

    assert {:ok, token} = MlDsaJwt.sign(claims, "HS256", "secret", opts)
    assert Assent.JWTAdapter.AssentJWT.sign(claims, "HS256", "secret", opts) == {:ok, token}
  end
end
