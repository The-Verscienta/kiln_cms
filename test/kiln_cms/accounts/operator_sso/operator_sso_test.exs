defmodule KilnCMS.Accounts.OperatorSsoTest do
  @moduledoc """
  The operator's ID token algorithm (#4002): the setting, the boot check, the
  config handed to Assent, and the compiled strategy that hands it over.

  `async: false`: `:sso_oidc` is global.
  """
  use ExUnit.Case, async: false

  alias AshAuthentication.Info
  alias KilnCMS.Accounts.OperatorSso
  alias KilnCMS.Accounts.OperatorSso.{MlDsaJwt, Strategy, Transformer}
  alias KilnCMS.Accounts.User
  alias KilnCMS.Crypto.Capabilities

  @caps %Capabilities{
    openssl: "OpenSSL 3.5.7 9 Jun 2026",
    kems: [:mlkem768],
    signatures: [:mldsa65],
    tls_groups: [:x25519mlkem768],
    ssh_kex: [:"mlkem768x25519-sha256"]
  }
  @no_ml_dsa %{@caps | openssl: "OpenSSL 3.0.13", signatures: []}

  setup do
    previous = Application.fetch_env!(:kiln_cms, :sso_oidc)
    on_exit(fn -> Application.put_env(:kiln_cms, :sso_oidc, previous) end)
    %{config: previous}
  end

  defp put_alg(config, alg),
    do: Application.put_env(:kiln_cms, :sso_oidc, Keyword.put(config, :id_token_alg, alg))

  describe "the setting" do
    test "env_id_token_alg!/1 takes the two exact names, and blank as RS256" do
      for blank <- [nil, "", " \n"], do: assert(OperatorSso.env_id_token_alg!(blank) == "RS256")
      assert OperatorSso.env_id_token_alg!("RS256") == "RS256"
      assert OperatorSso.env_id_token_alg!("ML-DSA-65") == "ML-DSA-65"

      for other <- ["rs256", "ML-DSA-65 ", "ML-DSA-87", "HS256", "none", "RS256,ML-DSA-65"] do
        error = assert_raise ArgumentError, fn -> OperatorSso.env_id_token_alg!(other) end
        assert error.message =~ "OIDC_ID_TOKEN_ALG=#{inspect(other)}"
      end
    end

    test "id_token_alg/1 is RS256 when unset, and an error for anything unknown" do
      assert OperatorSso.id_token_alg([]) == {:ok, "RS256"}
      assert OperatorSso.id_token_alg(id_token_alg: "ML-DSA-65") == {:ok, "ML-DSA-65"}

      for other <- ["", "HS256", :rs256, false] do
        assert {:error, message} = OperatorSso.id_token_alg(id_token_alg: other)
        assert message =~ "OIDC_ID_TOKEN_ALG"
      end
    end
  end

  describe "check_boot!/2" do
    test "refuses ML-DSA-65 on a runtime without it" do
      config = [enabled: true, id_token_alg: "ML-DSA-65"]
      assert OperatorSso.check_boot!(@caps, config) == :ok

      for caps <- [@no_ml_dsa, %{@caps | signatures: [:mldsa44, :mldsa87]}] do
        error = assert_raise RuntimeError, fn -> OperatorSso.check_boot!(caps, config) end
        assert error.message =~ "OIDC_ID_TOKEN_ALG=ML-DSA-65"
        assert error.message =~ "OpenSSL 3.5"
      end
    end

    test "refuses an unknown value, wherever it was set" do
      assert_raise ArgumentError, ~r/OIDC_ID_TOKEN_ALG="HS256"/, fn ->
        OperatorSso.check_boot!(@caps, enabled: true, id_token_alg: "HS256")
      end
    end

    test "asks nothing of the runtime for RS256, or without SSO compiled in" do
      assert OperatorSso.check_boot!(@no_ml_dsa, enabled: true) == :ok
      assert OperatorSso.check_boot!(@no_ml_dsa, enabled: true, id_token_alg: "RS256") == :ok
      assert OperatorSso.check_boot!(@no_ml_dsa, enabled: false, id_token_alg: "ML-DSA-65") == :ok
      assert OperatorSso.check_boot!(@no_ml_dsa, []) == :ok
    end

    test "is asked by the application's own start" do
      # The function is private and the suite's node has already started, so
      # this reads the source: without the call the check above is dead code.
      source = File.read!("lib/kiln_cms/application.ex")
      assert source =~ "KilnCMS.Accounts.OperatorSso.check_boot!(caps)"
    end
  end

  describe "the config handed to Assent" do
    @config [
      base_url: "https://idp.example.test",
      client_id: "c",
      id_token_signed_response_alg: "RS256",
      http_adapter: Assent.HTTPAdapter.Req
    ]

    test "is the one AshAuthentication built, when unset or RS256", %{config: config} do
      assert config[:id_token_alg] == nil
      assert Strategy.assent_config(@config) === {:ok, @config}

      put_alg(config, "RS256")
      assert Strategy.assent_config(@config) === {:ok, @config}
    end

    test "names ML-DSA-65 and its adapter, and changes nothing else", %{config: config} do
      put_alg(config, "ML-DSA-65")

      assert {:ok, given} = Strategy.assent_config(@config)
      assert Keyword.get_values(given, :id_token_signed_response_alg) == ["ML-DSA-65"]
      assert given[:jwt_adapter] == MlDsaJwt

      changed = [:id_token_signed_response_alg, :jwt_adapter]
      assert Keyword.drop(given, changed) == Keyword.drop(@config, changed)
    end

    test "is not built from an unknown setting: both halves of a sign-in refuse", %{
      config: config
    } do
      put_alg(config, "HS256")

      assert {:error, %ArgumentError{message: message}} = Strategy.authorize_url(@config)
      assert message =~ "OIDC_ID_TOKEN_ALG"
      assert {:error, %ArgumentError{}} = Strategy.callback(@config, %{"code" => "c"})
    end
  end

  describe "the compiled :sso strategy" do
    test "goes through OperatorSso.Strategy, with the strategies in their old order" do
      assert Info.strategy!(User, :sso).assent_strategy == Strategy

      assert User |> Info.authentication_strategies() |> Enum.map(& &1.name) ==
               [:sso, :api_key, :remember_me, :magic_link, :password]
    end

    # AshAuthentication keeps a second copy of each strategy under its actions.
    test "is the same one under its actions" do
      copies =
        for {{:authentication_action, _action}, %{name: :sso} = strategy} <-
              User.spark_dsl_config()[:persist],
            do: strategy.assent_strategy

      assert [_ | _] = copies
      assert Enum.uniq(copies) == [Strategy]
    end

    defp with_strategies(fun) do
      update_in(User.spark_dsl_config(), [[:authentication, :strategies], :entities], fun)
    end

    test "is left alone when SSO isn't compiled in" do
      dsl = with_strategies(&Enum.reject(&1, fn strategy -> strategy.name == :sso end))
      assert Transformer.transform(dsl) == {:ok, dsl}
    end

    test "fails the compile when it isn't a plain OIDC one" do
      dsl =
        with_strategies(
          &Enum.map(&1, fn
            %{name: :sso} = sso -> %{sso | assent_strategy: Assent.Strategy.Apple}
            strategy -> strategy
          end)
        )

      assert {:error, %Spark.Error.DslError{message: message}} = Transformer.transform(dsl)
      assert message =~ "Assent.Strategy.Apple"
    end
  end
end
