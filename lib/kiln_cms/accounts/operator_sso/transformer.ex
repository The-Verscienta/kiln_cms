defmodule KilnCMS.Accounts.OperatorSso.Transformer do
  @moduledoc """
  Points the `:sso` strategy at `KilnCMS.Accounts.OperatorSso.Strategy`
  (#4002).

  `oidc` sets `assent_strategy` itself and has no option for it, and
  `id_token_signed_response_alg` takes only the algorithms Joken knows, which
  ML-DSA-65 is not among. Remove this, the extension and the strategy once
  ash_authentication accepts the name.

  Does nothing when SSO isn't compiled in. If `:sso` is ever something other
  than a plain OIDC strategy, compilation fails: replacing it blindly could
  drop a check the other strategy makes.
  """

  use Spark.Dsl.Transformer

  alias AshAuthentication.Info
  alias AshAuthentication.Strategy.OAuth2
  alias KilnCMS.Accounts.OperatorSso
  alias Spark.Dsl.Transformer
  alias Spark.Error.DslError

  @path [:authentication, :strategies]

  # Before the strategies' own transformer, which stores a copy of each one
  # under its actions.
  @impl true
  def after?(AshAuthentication.Transformer), do: true
  def after?(_transformer), do: false

  @impl true
  def before?(AshAuthentication.Strategy.Custom.Transformer), do: true
  def before?(_transformer), do: false

  @impl true
  def transform(dsl_state) do
    case dsl_state |> Info.authentication_strategies() |> Enum.find(&(&1.name == :sso)) do
      nil ->
        {:ok, dsl_state}

      %OAuth2{assent_strategy: Assent.Strategy.OIDC} = sso ->
        {:ok,
         Transformer.replace_entity(
           dsl_state,
           @path,
           %{sso | assent_strategy: OperatorSso.Strategy},
           &(&1.name == :sso)
         )}

      other ->
        {:error,
         DslError.exception(
           module: Transformer.get_persisted(dsl_state, :module),
           path: @path ++ [:sso],
           message:
             "the :sso strategy must be a plain `oidc` one, so that " <>
               "#{inspect(OperatorSso.Strategy)} can stand in for Assent.Strategy.OIDC; " <>
               "got #{inspect(other.__struct__)} using " <>
               "#{inspect(Map.get(other, :assent_strategy))}"
         )}
    end
  end
end
