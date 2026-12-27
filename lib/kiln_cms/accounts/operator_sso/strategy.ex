defmodule KilnCMS.Accounts.OperatorSso.Strategy do
  @moduledoc """
  `Assent.Strategy.OIDC` with the operator's ID token algorithm (#4002).

  AshAuthentication calls this in place of Assent's strategy
  (`KilnCMS.Accounts.OperatorSso.Transformer` puts it there), because its DSL
  has no way to name an algorithm Joken doesn't know or to pass Assent a JWT
  adapter. Assent still runs the whole flow, and it refuses a token whose `alg`
  isn't the expected one before it looks for a key.

  Under `RS256` the config reaches Assent unchanged. A setting that is neither
  name refuses the sign-in.
  """

  @behaviour Assent.Strategy

  alias Assent.Strategy.OIDC
  alias KilnCMS.Accounts.OperatorSso
  alias KilnCMS.Accounts.OperatorSso.MlDsaJwt

  @impl true
  def authorize_url(config) do
    with {:ok, config} <- assent_config(config), do: OIDC.authorize_url(config)
  end

  @impl true
  def callback(config, params) do
    with {:ok, config} <- assent_config(config), do: OIDC.callback(config, params)
  end

  @doc "The config Assent gets: `config` itself, unless ML-DSA-65 is expected."
  @spec assent_config(keyword()) :: {:ok, keyword()} | {:error, Exception.t()}
  def assent_config(config) do
    case OperatorSso.id_token_alg() do
      {:ok, "RS256"} ->
        {:ok, config}

      {:ok, "ML-DSA-65"} ->
        {:ok,
         Keyword.merge(config, id_token_signed_response_alg: "ML-DSA-65", jwt_adapter: MlDsaJwt)}

      {:error, message} ->
        {:error, ArgumentError.exception(message)}
    end
  end
end
