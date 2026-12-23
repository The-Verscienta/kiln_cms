defmodule KilnCMSWeb.OperatorSsoMlDsaTest do
  @moduledoc """
  Operator SSO with `OIDC_ID_TOKEN_ALG=ML-DSA-65` (#4002), over HTTP through
  `/auth/user/sso` against `KilnCMS.SiteSsoFixtures`'s stub provider.

  Every refusal looks alike from the browser, so `assert_refused/2` first signs
  in with the same key and options less the one part under test, and each test
  then checks the reason logged (the adapter's, or Assent's own).

  `async: false`: the strategy's HTTP adapter and `:sso_oidc` are global.
  """
  use KilnCMSWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias KilnCMS.SiteSsoFixtures, as: F

  @operator_secret "kiln-test-secret"

  setup do
    put_env(:ash_authentication, :http_adapter, {
      Assent.HTTPAdapter.Req,
      plug: {Req.Test, KilnCMS.Accounts.SiteSso}
    })

    :ok
  end

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, was} -> Application.put_env(app, key, was)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  defp put_alg(alg) do
    config = Application.fetch_env!(:kiln_cms, :sso_oidc)
    put_env(:kiln_cms, :sso_oidc, Keyword.put(config, :id_token_alg, alg))
  end

  # A whole sign-in in a fresh browser: `opts` are the stub provider's, plus
  # `:claims` and `:state` to replace what an honest provider would return.
  defp sign_in(key, opts) do
    {claims, opts} = Keyword.pop(opts, :claims, %{})
    {state, opts} = Keyword.pop(opts, :state)
    opts = Keyword.put_new(opts, :alg, "ML-DSA-65")

    F.stub_provider!(key, %{}, jwks: %{"keys" => []})
    conn = get(build_conn(), "/auth/user/sso")
    query = conn |> redirected_to(302) |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    claims =
      Map.merge(
        %{
          "aud" => "kiln-test-client",
          "email" => "operator-ml-dsa-#{System.unique_integer([:positive])}@example.com",
          "nonce" => query["nonce"]
        },
        claims
      )

    F.stub_provider!(key, claims, opts)
    get(conn, "/auth/user/sso/callback", %{"code" => "c0de", "state" => state || query["state"]})
  end

  defp assert_signed_in(conn) do
    assert redirected_to(conn) == "/account"
    assert is_binary(get_session(conn, "user_token"))
  end

  defp assert_refused(key, mutation) do
    assert_signed_in(sign_in(key, []))
    {conn, log} = with_log(fn -> sign_in(key, mutation) end)

    assert redirected_to(conn) == "/sign-in"
    assert get_session(conn, "user_token") == nil
    log
  end

  defp jwks(key, change) do
    jwk =
      key.public |> Map.merge(change) |> Map.reject(fn {_field, value} -> value == :absent end)

    [jwks: %{"keys" => [jwk]}]
  end

  describe "expecting ML-DSA-65" do
    @describetag :ml_dsa

    setup do
      put_alg("ML-DSA-65")
      %{key: F.ml_dsa_signing_key()}
    end

    test "a token the provider's key signed signs the user in", %{key: key} do
      assert_signed_in(sign_in(key, []))
    end

    test "the key is picked by kid among several", %{key: key} do
      other = F.ml_dsa_signing_key("other")
      keys = %{"keys" => [F.signing_key("rsa").public, other.public, key.public]}
      assert_signed_in(sign_in(key, jwks: keys))
    end

    test "an altered payload is refused", %{key: key} do
      alter = fn token ->
        [header, payload, signature] = String.split(token, ".")

        payload =
          payload
          |> Base.url_decode64!(padding: false)
          |> JSON.decode!()
          |> Map.put("email", "someone-else@example.com")
          |> JSON.encode!()
          |> Base.url_encode64(padding: false)

        Enum.join([header, payload, signature], ".")
      end

      assert assert_refused(key, tamper: alter) =~ "the signature does not match"
    end

    test "another key's signature is refused", %{key: key} do
      log = assert_refused(key, sign_with: F.ml_dsa_signing_key(key.kid))
      assert log =~ "the signature does not match"
    end

    test "an RS256 token is refused, though its key is published and it is valid", %{key: key} do
      rsa = F.signing_key("rsa")
      keys = %{"keys" => [key.public, rsa.public]}
      mutation = [alg: "RS256", sign_with: rsa, jwks: keys]
      assert assert_refused(key, mutation) =~ ~s(to be \\"ML-DSA-65\\", got: \\"RS256\\")

      # The same token signs in where RS256 is expected.
      put_alg("RS256")
      assert_signed_in(sign_in(key, mutation))
    end

    test "alg none is refused, with or without a signature", %{key: key} do
      for tamper <- [& &1, &(&1 <> "c2ln")] do
        assert assert_refused(key, alg: "none", tamper: tamper) =~ ~s(got: \\"none\\")
      end
    end

    test "HS256 with the client secret is refused", %{key: key} do
      log = assert_refused(key, alg: "HS256", client_secret: @operator_secret)
      assert log =~ ~s(got: \\"HS256\\")
    end

    test "a header with crit is refused", %{key: key} do
      assert assert_refused(key, header: %{"crit" => ["x"], "x" => 1}) =~ "crit"
    end

    test "a published key that isn't an ML-DSA-65 one is refused", %{key: key} do
      short = key.public["pub"] |> Base.url_decode64!(padding: false) |> binary_part(0, 1951)

      for {change, sentence} <- [
            {%{"kty" => "OKP"}, "JWK kty is not AKP"},
            {%{"alg" => "ML-DSA-87"}, "JWK alg is not ML-DSA-65"},
            {%{"alg" => :absent}, "JWK alg is not ML-DSA-65"},
            {%{"pub" => Base.url_encode64(short, padding: false)}, "JWK pub is not 1952 bytes"},
            {%{"priv" => "c2VlZA"}, "contains a private key"},
            {%{"use" => "enc"}, "JWK use is not sig"}
          ] do
        assert assert_refused(key, jwks(key, change)) =~ sentence
      end
    end

    test "iss, aud, exp and nonce are still checked, and state", %{key: key} do
      for {claim, value} <- [
            {"iss", "https://other-idp.example.test"},
            {"aud", "another-client"},
            {"exp", :os.system_time(:second) - 1},
            {"nonce", "another-nonce"}
          ] do
        log = assert_refused(key, claims: %{claim => value})
        assert log =~ "expected `#{claim}` in claims"
      end

      assert assert_refused(key, state: "another-state") =~ "CallbackCSRFError"
    end
  end

  # No `:ml_dsa` tag: Assent compares `alg` before it looks for a key, so the
  # header alone decides, and CI's own OTP can run this.
  describe "expecting RS256, or with nothing set" do
    test "a token whose header says ML-DSA-65 is refused" do
      key = F.signing_key()

      forge = fn token ->
        [_header, payload, signature] = String.split(token, ".")
        header = JSON.encode!(%{"alg" => "ML-DSA-65", "kid" => key.kid})
        Enum.join([Base.url_encode64(header, padding: false), payload, signature], ".")
      end

      for alg <- [nil, "RS256"] do
        put_alg(alg)
        assert_signed_in(sign_in(key, alg: "RS256"))

        {refused, log} = with_log(fn -> sign_in(key, alg: "RS256", tamper: forge) end)
        assert log =~ ~s(to be \\"RS256\\", got: \\"ML-DSA-65\\")
        assert redirected_to(refused) == "/sign-in"
        assert get_session(refused, "user_token") == nil
      end
    end
  end

  test "an unknown setting refuses the sign-in before it leaves for the provider" do
    put_alg("HS256")
    F.stub_provider!(F.signing_key(), %{})

    {conn, log} = with_log(fn -> get(build_conn(), "/auth/user/sso") end)
    assert redirected_to(conn) == "/sign-in"
    assert log =~ "OIDC_ID_TOKEN_ALG"
  end
end
