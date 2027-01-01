defmodule KilnCMS.Accounts.OperatorSso do
  @moduledoc """
  Two settings of the operator's provider (`OIDC_*`, the `:sso` strategy). A
  site's own provider (`KilnCMS.Accounts.SiteSso`) reads neither.

  ## The ID token's algorithm (#4002)

  `RS256`, the default, or `ML-DSA-65` (RFC 9964), set by `OIDC_ID_TOKEN_ALG`.
  Exactly one is accepted at a time. A token signed with the other is refused,
  and a setting that can't be honoured stops the boot or the sign-in: nothing
  falls back to RS256. `KilnCMS.Accounts.OperatorSso.Strategy` applies it to
  each sign-in.

  ## The provider's second step (ADR 0125)

  `OIDC_MFA_MAX_AGE`, whole seconds, off when unset. With it on, a sign-in
  through this provider whose ID token says the person passed a second step
  there (`mfa` in `amr`) no more than that long ago (`auth_time`) is not asked
  for Kiln's own code (`second_step/3`). Read at start-up, so turning it on or
  off takes a restart and no rebuild. A value that isn't a whole number of
  seconds from 1 to 86400 (a day) stops the boot.
  """

  alias KilnCMS.Crypto.Capabilities

  @rs256 "RS256"
  @ml_dsa_65 "ML-DSA-65"
  @algorithms [@rs256, @ml_dsa_65]

  # The longest `OIDC_MFA_MAX_AGE` Kiln accepts: a day. A provider step older
  # than that is no longer the person at the keyboard (ADR 0125).
  @max_mfa_age 86_400

  # How far ahead of this server's clock an `auth_time` may be and still count:
  # the provider's clock and this one may differ by this much.
  @clock_skew 60

  @typedoc ~s(`"RS256"` or `"ML-DSA-65"`, as a token's `alg` header spells them.)
  @type alg :: String.t()

  @typedoc "Why `second_step/3` did not accept the provider's second step."
  @type refusal ::
          :off | :no_id_token | :malformed | :no_mfa | :no_auth_time | :future | :too_old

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
  `OIDC_MFA_MAX_AGE` as seconds, or `nil` (off) when unset or blank. Anything
  but a whole number from 1 to 86400 raises, naming the variable, so a typo or
  a unit (`12h`) can't quietly leave the setting off or on. For
  `config/runtime/prod/sso.exs`.
  """
  @spec env_mfa_max_age!(String.t() | nil) :: pos_integer() | nil
  def env_mfa_max_age!(nil), do: nil

  def env_mfa_max_age!(value) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" ->
        nil

      match?({_seconds, ""}, Integer.parse(trimmed)) ->
        {seconds, ""} = Integer.parse(trimmed)
        if seconds in 1..@max_mfa_age, do: seconds, else: raise(ArgumentError, bad_age(value))

      true ->
        raise ArgumentError, bad_age(value)
    end
  end

  @doc """
  The age limit in force, from `config :kiln_cms, :sso_oidc, mfa_max_age:`:
  `{:ok, nil}` when off, `{:ok, seconds}` when on, an error for anything else.
  """
  @spec mfa_max_age(keyword()) :: {:ok, pos_integer() | nil} | {:error, String.t()}
  def mfa_max_age(config \\ Application.get_env(:kiln_cms, :sso_oidc, [])) do
    case Keyword.get(config, :mfa_max_age) do
      nil -> {:ok, nil}
      seconds when is_integer(seconds) and seconds in 1..@max_mfa_age -> {:ok, seconds}
      other -> {:error, bad_age(other)}
    end
  end

  @doc """
  Whether the provider's second step may stand in for Kiln's: the setting is
  on and well-formed, and SSO is compiled in. A malformed setting is off here
  (and stops the boot, `check_boot!/2`).
  """
  @spec accept_mfa?(keyword()) :: boolean()
  def accept_mfa?(config \\ Application.get_env(:kiln_cms, :sso_oidc, [])) do
    config[:enabled] == true and
      match?({:ok, seconds} when is_integer(seconds), mfa_max_age(config))
  end

  @doc """
  When the person signing in passed a second step at the provider, read from
  `oauth_tokens`, the token map of this sign-in's callback.

  `{:ok, auth_time}` only when the setting is on and the ID token's payload has
  `"mfa"` in `amr` (a list of strings) and an integer `auth_time` no older than
  the limit and no more than #{@clock_skew} seconds ahead of `now`. Anything
  else is `{:error, refusal}`, and Kiln asks for its own code as before.

  The token is not verified again here, and must not be read from anywhere
  else: `oauth_tokens` is the map `Assent.Strategy.OIDC.callback/2` returned
  for this request, whose `"id_token"` it has just checked (signature, `iss`,
  `aud`, `exp`, `nonce`) before handing back the claims it strips these two
  from. Only the strategy's callback reaches the action that holds it
  (`User.:register_with_sso`, AshAuthentication's own calls only).
  """
  @spec second_step(map() | nil, DateTime.t(), keyword()) ::
          {:ok, DateTime.t()} | {:error, refusal()}
  def second_step(
        oauth_tokens,
        now \\ DateTime.utc_now(),
        config \\ Application.get_env(:kiln_cms, :sso_oidc, [])
      ) do
    with {:on, true, {:ok, max_age}} <- {:on, accept_mfa?(config), mfa_max_age(config)},
         {:ok, token} <- id_token(oauth_tokens),
         {:ok, claims} <- payload(token),
         :ok <- mfa(claims["amr"]),
         {:ok, at} <- auth_time(claims["auth_time"]) do
      # In microseconds: whole seconds would truncate, and accept a step up
      # to a second older than the limit.
      age = DateTime.diff(now, at, :microsecond)

      cond do
        age < -@clock_skew * 1_000_000 -> {:error, :future}
        age > max_age * 1_000_000 -> {:error, :too_old}
        true -> {:ok, at}
      end
    else
      {:on, _off, _age} -> {:error, :off}
      {:error, _reason} = refused -> refused
    end
  end

  defp id_token(%{"id_token" => token}) when is_binary(token) and token != "", do: {:ok, token}
  defp id_token(_tokens), do: {:error, :no_id_token}

  # The payload of a compact JWS, as the provider sent it. Its signature was
  # checked by Assent in this same request (see `second_step/3`).
  defp payload(token) do
    with [_header, payload, _signature] <- String.split(token, "."),
         {:ok, json} <- Base.url_decode64(payload, padding: false),
         {:ok, %{} = claims} <- Jason.decode(json) do
      {:ok, claims}
    else
      _malformed -> {:error, :malformed}
    end
  end

  defp mfa(amr) when is_list(amr) do
    if Enum.all?(amr, &is_binary/1) and "mfa" in amr, do: :ok, else: {:error, :no_mfa}
  end

  defp mfa(_amr), do: {:error, :no_mfa}

  defp auth_time(seconds) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> {:ok, at}
      {:error, _out_of_range} -> {:error, :no_auth_time}
    end
  end

  defp auth_time(_seconds), do: {:error, :no_auth_time}

  @doc """
  Raises when SSO is compiled in and this runtime can't verify the ID tokens
  it is set to expect: every SSO sign-in would then fail. Also when
  `:mfa_max_age` is set to anything but a whole number of seconds from 1 to
  86400.

  Checked when the application starts and not in `sso.exs`, so a release's
  `eval` commands (migrations, a restore) still run on such a node. A bad
  `OIDC_MFA_MAX_AGE` is refused earlier, in `sso.exs` itself
  (`env_mfa_max_age!/1`), and so stops those commands too.
  """
  @spec check_boot!(Capabilities.t(), keyword()) :: :ok
  def check_boot!(
        %Capabilities{} = caps,
        config \\ Application.get_env(:kiln_cms, :sso_oidc, [])
      ) do
    if config[:enabled] do
      check_alg!(id_token_alg(config), caps)
      check_age!(mfa_max_age(config))
    else
      :ok
    end
  end

  defp check_age!({:ok, _seconds_or_off}), do: :ok
  defp check_age!({:error, message}), do: raise(ArgumentError, message)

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

  defp bad_age(value) do
    "OIDC_MFA_MAX_AGE=#{inspect(value)} is not an age Kiln accepts: give whole seconds " <>
      "from 1 to #{@max_mfa_age} (12 hours is 43200), or leave it unset to always ask " <>
      "for Kiln's own code. See docs/sso.md."
  end

  defp unknown(value) do
    "OIDC_ID_TOKEN_ALG=#{inspect(value)} is not an ID token algorithm Kiln accepts: use " <>
      "RS256 (the default) or ML-DSA-65, spelled exactly so. See docs/sso.md."
  end
end
