defmodule KilnCMS.Accounts.OperatorSso do
  @moduledoc """
  Which signature algorithm the operator's provider (`OIDC_*`, the `:sso`
  strategy) signs its ID tokens with (#4002): `RS256`, the default, or
  `ML-DSA-65` (RFC 9964), set by `OIDC_ID_TOKEN_ALG`.

  Exactly one is accepted at a time. A token signed with the other is refused,
  and a setting that can't be honoured stops the boot or the sign-in: nothing
  falls back to RS256.

  `KilnCMS.Accounts.OperatorSso.Strategy` applies the setting to each sign-in.
  A site's own provider (`KilnCMS.Accounts.SiteSso`) does not read it.
  """

  alias KilnCMS.Crypto.Capabilities

  @rs256 "RS256"
  @ml_dsa_65 "ML-DSA-65"
  @algorithms [@rs256, @ml_dsa_65]

  @typedoc ~s(`"RS256"` or `"ML-DSA-65"`, as a token's `alg` header spells them.)
  @type alg :: String.t()

  @doc """
  `OIDC_ID_TOKEN_ALG` as an algorithm: unset or blank is `RS256`. Any other
  value than the two exact names raises, so a typo can't leave SSO expecting
  an algorithm the operator didn't choose. For `config/runtime/prod/sso.exs`.
  """
  @spec env_id_token_alg!(String.t() | nil) :: alg()
  def env_id_token_alg!(nil), do: @rs256
  def env_id_token_alg!(value) when value in @algorithms, do: value

  def env_id_token_alg!(value) when is_binary(value) do
    if String.trim(value) == "", do: @rs256, else: raise(ArgumentError, unknown(value))
  end

  @doc """
  The algorithm in force, from `config :kiln_cms, :sso_oidc, id_token_alg:`.
  `RS256` when unset; an error for anything that isn't one of the two names.
  """
  @spec id_token_alg(keyword()) :: {:ok, alg()} | {:error, String.t()}
  def id_token_alg(config \\ Application.get_env(:kiln_cms, :sso_oidc, [])) do
    case Keyword.get(config, :id_token_alg) do
      nil -> {:ok, @rs256}
      alg when alg in @algorithms -> {:ok, alg}
      other -> {:error, unknown(other)}
    end
  end

  @doc """
  Raises when SSO is compiled in and this runtime can't verify the ID tokens
  it is set to expect: every SSO sign-in would then fail.

  Checked when the application starts and not in `sso.exs`, so a release's
  `eval` commands (migrations, a restore) still run on such a node.
  """
  @spec check_boot!(Capabilities.t(), keyword()) :: :ok
  def check_boot!(
        %Capabilities{} = caps,
        config \\ Application.get_env(:kiln_cms, :sso_oidc, [])
      ) do
    if config[:enabled], do: check_alg!(id_token_alg(config), caps), else: :ok
  end

  defp check_alg!({:ok, @rs256}, _caps), do: :ok
  defp check_alg!({:error, message}, _caps), do: raise(ArgumentError, message)

  defp check_alg!({:ok, @ml_dsa_65}, caps) do
    if Capabilities.ml_dsa_65?(caps) do
      :ok
    else
      raise """
      OIDC_ID_TOKEN_ALG=ML-DSA-65, but this runtime can't verify ML-DSA-65 signatures \
      (#{Capabilities.summary(caps)}). Every single sign-on would fail. Run a release built \
      on an OTP compiled against OpenSSL 3.5 or later (the official image is), or unset \
      OIDC_ID_TOKEN_ALG if your provider signs with RS256. See docs/sso.md.
      """
    end
  end

  defp unknown(value) do
    "OIDC_ID_TOKEN_ALG=#{inspect(value)} is not an ID token algorithm Kiln accepts: use " <>
      "RS256 (the default) or ML-DSA-65, spelled exactly so. See docs/sso.md."
  end
end
