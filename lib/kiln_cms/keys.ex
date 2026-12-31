defmodule KilnCMS.Keys do
  @moduledoc """
  Named-secret resolution through pluggable providers (Drupal-Key-style —
  see `KilnCMS.Keys.Provider` and `docs/direct-email-delivery-plan.md`).

  Consumers call `fetch(:dkim)` and get the secret material from wherever the
  operator pointed the key: an env var, a file, or the encrypted database
  column. The registry is deliberately a single named key until a second
  consumer needs one.

  Also home to the RSA key-handling helpers shared by the DKIM settings
  actions (generation, PEM validation, public-key derivation for the DNS TXT
  record).
  """

  alias KilnCMS.Keys.Providers
  alias KilnCMS.Mail.KeySource

  @providers %{
    database: Providers.Database,
    env: Providers.Env,
    file: Providers.File
  }

  @provider_names Map.keys(@providers)

  @doc "Provider names in UI order: preferred production tiers first."
  def provider_names, do: [:env, :file, :database]

  @doc "The implementing module for a provider name."
  @spec provider!(atom()) :: module()
  def provider!(name) when name in @provider_names, do: Map.fetch!(@providers, name)

  @doc """
  Resolve a named key's secret material via its configured provider.

  `:dkim` — the DKIM signing key; provider choice and config live on the
  `KilnCMS.Mail.Settings` singleton. `{:error, :not_configured}` when the
  settings row doesn't exist yet.

  `:provenance` — the content-signing key for C2PA-*style* signed artifacts
  (#340). Its source is config, not the DB singleton: `config :kiln_cms,
  KilnCMS.Provenance, signing_key: {:env, %{"var" => …}} | {:file, %{"path" =>
  …}} | :dkim`. `:dkim` reuses the mail signing key (the same "this org's RSA
  key" the issue points at), once it is confirmed (`KilnCMS.Mail.KeySource`); the tuple forms resolve through the env/file
  providers, letting an operator point at a dedicated content-signing key.
  When the configured variable is unset, the key `/setup` generated and
  stored encrypted (`KilnCMS.Provenance.Settings`, #1929) is used instead.

  `:provenance_ml_dsa` — the mounted ML-DSA-65 content-signing key (#3829):
  `ml_dsa_signing_key: {:env, …} | {:file, …}` in the same config, from
  `KILN_PROVENANCE_ML_DSA_KEY_FILE`. The mounted key only:
  `KilnCMS.Provenance.MlDsaKey` knows the generated one.

  `:billing_secret_key` / `:billing_webhook_secret` — the payment-provider API
  key and inbound-webhook signing secret (#337 Phase 2). Provider choice and
  config live on the `KilnCMS.Billing.Settings` singleton, one pair of columns
  per secret so the two can be sourced and rotated independently.

  `:challenge_secret` — the human-verification provider's secret key (#2249).
  Operator config only (`config :kiln_cms, KilnCMS.Challenge, secret_key:
  {:env, …} | {:file, …}`, from `CHALLENGE_SECRET_KEY` or
  `CHALLENGE_SECRET_KEY_FILE`); the database provider is refused.
  """
  @spec fetch(
          :dkim
          | :provenance
          | :provenance_ml_dsa
          | :billing_secret_key
          | :billing_webhook_secret
          | :challenge_secret
        ) ::
          {:ok, binary()} | {:error, term()}
  def fetch(:dkim) do
    case KilnCMS.Mail.get_settings() do
      nil -> {:error, :not_configured}
      settings -> fetch_for(settings)
    end
  end

  def fetch(name) when name in [:billing_secret_key, :billing_webhook_secret] do
    case KilnCMS.Billing.get_settings() do
      nil -> {:error, :not_configured}
      settings -> fetch_billing(settings, billing_secret(name))
    end
  end

  # The human-verification provider's secret (#2249). Operator config only —
  # `config :kiln_cms, KilnCMS.Challenge, secret_key: {:env, …} | {:file, …}` —
  # and never the database provider: there is no settings row for it, and a
  # secret a site could write would be a secret a site could read back.
  def fetch(:challenge_secret) do
    case Keyword.get(Application.get_env(:kiln_cms, KilnCMS.Challenge, []), :secret_key) do
      {provider, config} when provider in [:env, :file] -> provider!(provider).fetch(config)
      nil -> {:error, :not_configured}
      other -> {:error, {:invalid_key_source, other}}
    end
  end

  def fetch(:provenance) do
    case Application.get_env(:kiln_cms, KilnCMS.Provenance, [])[:signing_key] do
      # Only a key Kiln is known to have saved: content is verified with the public
      # half Kiln itself publishes, so a changed row must not choose it.
      :dkim ->
        case KilnCMS.Mail.get_settings() do
          nil -> {:error, :not_configured}
          settings -> confirmed_mail_key(settings)
        end

      {provider, config} when provider in @provider_names ->
        # An unset variable is "no key mounted", so the key `/setup` generated
        # (#1929) signs instead. Anything else the source answers stands: a
        # mounted file that cannot be read must fail loudly, not sign with a
        # different key.
        case provider!(provider).fetch(config) do
          {:error, {:env_var_unset, _var}} = unset -> stored_provenance_key(unset)
          result -> result
        end

      nil ->
        stored_provenance_key({:error, :not_configured})

      other ->
        {:error, {:invalid_key_source, other}}
    end
  end

  # The mounted ML-DSA-65 key (#3829). Unlike `:provenance` it has no fallback
  # and an unset variable is an error: a source is only there because an
  # operator configured one. The generated key is a database row that
  # `KilnCMS.Provenance.MlDsaKey` checks as it reads it, so the database
  # provider is refused here.
  def fetch(:provenance_ml_dsa) do
    case Application.get_env(:kiln_cms, KilnCMS.Provenance, [])[:ml_dsa_signing_key] do
      {provider, config} when provider in [:env, :file] -> provider!(provider).fetch(config)
      nil -> {:error, :not_configured}
      other -> {:error, {:invalid_key_source, other}}
    end
  end

  @doc """
  Whether a provenance signing key is **mounted** in this environment and
  resolves: `KILN_PROVENANCE_PRIVATE_KEY`, `KILN_PROVENANCE_KEY_FILE`,
  `KILN_PROVENANCE_ML_DSA_KEY_FILE`, or a configured `{:env, …}` / `{:file, …}`
  source. A mounted key wins over the generated one of its type, so the staging
  scrub warns when one resolves: a staging application given production's would
  sign as production whatever the scrub did to the database (#2974).
  """
  @spec provenance_key_mounted?() :: boolean()
  def provenance_key_mounted?,
    do: rsa_provenance_key_mounted?() or match?({:ok, _pem}, fetch(:provenance_ml_dsa))

  defp rsa_provenance_key_mounted? do
    case Application.get_env(:kiln_cms, KilnCMS.Provenance, [])[:signing_key] do
      {provider, config} when provider in [:env, :file] ->
        match?({:ok, _pem}, provider!(provider).fetch(config))

      _generated_or_dkim ->
        false
    end
  end

  defp confirmed_mail_key(settings) do
    case KeySource.fetch_confirmed(settings) do
      {:error, reason} = refused when reason in [:unconfirmed_mail_key, :decrypt_failed] ->
        KilnCMS.Provenance.warn_mail_key_once(reason)
        refused

      # Settled, so a refusal after this is a new one, and is logged again.
      {:ok, _pem} = confirmed ->
        KilnCMS.Provenance.forget_mail_key_logged()
        confirmed

      none ->
        none
    end
  end

  @doc "Whether content is set to be signed with the mail key (`signing_key: :dkim`)."
  @spec content_signed_with_mail_key?() :: boolean()
  def content_signed_with_mail_key?,
    do: Application.get_env(:kiln_cms, KilnCMS.Provenance, [])[:signing_key] == :dkim

  # The generated key, or the configured source's own error when there is none
  # (so the operator still reads which variable to set).
  defp stored_provenance_key(fallback) do
    case KilnCMS.Provenance.stored_key() do
      {:ok, pem} -> {:ok, pem}
      {:error, :unverified_stored_key} = refused -> refused
      {:error, _none} -> fallback
    end
  end

  @doc """
  Resolve the DKIM key material from an already-loaded settings row — lets
  callers that have just read the singleton (e.g. `KilnCMS.Mail.dkim_config/0`)
  avoid a second read and keep the selector and key from one snapshot.
  """
  @spec fetch_for(KilnCMS.Mail.Settings.t()) :: {:ok, binary()} | {:error, term()}
  def fetch_for(settings), do: KeySource.fetch(settings)

  @doc "Whether `provider` accepts a generated key (vs pointing at an external source)."
  @spec writable?(atom()) :: boolean()
  def writable?(provider), do: provider!(provider).writable?()

  # Each billing secret has its own provider/config/
  # ciphertext trio on the settings row (`KilnCMS.Billing.Settings.fields/1`).
  @doc """
  Resolve one billing secret from an already-loaded settings row, so a caller
  that has read the singleton judges the row and the secret from one snapshot
  (`KilnCMS.Billing.unreadable_secrets/0`).

  `secret` is the resource's own name for it, `:secret_key` or
  `:webhook_secret`. The result is trimmed: the `:file` provider returns
  whatever is on disk, and a mounted secret routinely ends in a newline, which
  inside an `Authorization: Bearer …` header produces an opaque provider
  rejection rather than anything an operator could diagnose. A source that
  holds only whitespace is `{:error, :empty_secret}`, told apart from
  `:no_key_generated` (nothing stored).
  """
  @spec fetch_billing(KilnCMS.Billing.Settings.t(), :secret_key | :webhook_secret) ::
          {:ok, binary()} | {:error, term()}
  def fetch_billing(settings, secret) do
    {provider_field, config_field, encrypted_field} = KilnCMS.Billing.Settings.fields(secret)

    provider = Map.fetch!(settings, provider_field)

    config =
      case provider do
        :database -> %{"encrypted" => Map.fetch!(settings, encrypted_field)}
        _env_or_file -> Map.get(settings, config_field) || %{}
      end

    with {:ok, value} <- provider!(provider).fetch(config) do
      case String.trim(value) do
        "" -> {:error, :empty_secret}
        trimmed -> {:ok, trimmed}
      end
    end
  end

  # Registry names are prefixed (`:billing_secret_key`) so the global namespace
  # stays unambiguous; the resource names its own columns unprefixed.
  defp billing_secret(:billing_secret_key), do: :secret_key
  defp billing_secret(:billing_webhook_secret), do: :webhook_secret

  ## RSA / PEM helpers

  @doc """
  Generate a fresh RSA-2048 private key as PKCS#1 PEM (`BEGIN RSA PRIVATE
  KEY`) — the format gen_smtp's DKIM signer consumes via `{:pem_plain, pem}`.
  """
  @spec generate_rsa_pem() :: binary()
  def generate_rsa_pem do
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
  end

  @doc """
  Validate that `pem` parses as an RSA private key. PKCS#8 (`BEGIN PRIVATE
  KEY`) is rejected with a distinct error so the settings UI can say
  "convert with `openssl rsa`" instead of a generic parse failure.
  """
  @spec validate_private_key_pem(binary()) :: :ok | {:error, term()}
  def validate_private_key_pem(pem) when is_binary(pem) do
    case decode_rsa_private_key(pem) do
      {:ok, _key} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Derive the DKIM TXT record's `p=` value — base64 of the SubjectPublicKeyInfo
  DER (RFC 6376) — from an RSA private key PEM.
  """
  @spec rsa_public_key_b64(binary()) :: {:ok, String.t()} | {:error, term()}
  def rsa_public_key_b64(pem) do
    with {:ok, key} <- decode_rsa_private_key(pem) do
      {:ok, key |> rsa_public_key() |> rsa_public_key_der_b64()}
    end
  end

  @doc """
  Decode an RSA **public** key from a PEM that may hold either half: a
  SubjectPublicKeyInfo / PKCS#1 public key (`BEGIN PUBLIC KEY` / `BEGIN RSA
  PUBLIC KEY`), or an RSA private key whose public half is derived.

  Verification only ever needs the public half, so a *retired* signing key can
  be registered as the public key alone and its private half destroyed
  (`KilnCMS.Provenance.KeyRegistry`).
  """
  @spec rsa_public_key_from_pem(binary()) :: {:ok, tuple()} | {:error, term()}
  def rsa_public_key_from_pem(pem) when is_binary(pem) do
    case :public_key.pem_decode(pem) do
      [{:SubjectPublicKeyInfo, _der, :not_encrypted} = entry | _rest] ->
        case :public_key.pem_entry_decode(entry) do
          {:RSAPublicKey, _modulus, _exponent} = key -> {:ok, key}
          _other -> {:error, :not_an_rsa_public_key}
        end

      [{:RSAPublicKey, _der, :not_encrypted} = entry | _rest] ->
        {:ok, :public_key.pem_entry_decode(entry)}

      # No public entry — accept a private key PEM and derive the public half.
      _other ->
        with {:ok, private_key} <- decode_rsa_private_key(pem) do
          {:ok, rsa_public_key(private_key)}
        end
    end
  rescue
    _e -> {:error, :invalid_pem}
  end

  @doc """
  Base64 of the SubjectPublicKeyInfo DER for an RSA key record — accepts the
  public record directly or a private one (public half derived). This DER is
  what key fingerprints (`key_id`) are taken over.
  """
  @spec rsa_public_key_der_b64(tuple()) :: String.t()
  def rsa_public_key_der_b64({:RSAPublicKey, _modulus, _exponent} = public_key) do
    {:SubjectPublicKeyInfo, der, :not_encrypted} =
      :public_key.pem_entry_encode(:SubjectPublicKeyInfo, public_key)

    Base.encode64(der)
  end

  def rsa_public_key_der_b64(private_key),
    do: private_key |> rsa_public_key() |> rsa_public_key_der_b64()

  @doc """
  Decode an RSA private key PEM to the `:public_key` record used by
  `:public_key.sign/3` (shared by the provenance signer, #340). Same PKCS#1
  requirement as DKIM — PKCS#8 is rejected with `:pkcs8_unsupported`.
  """
  @spec rsa_private_key(binary()) :: {:ok, tuple()} | {:error, term()}
  def rsa_private_key(pem) when is_binary(pem), do: decode_rsa_private_key(pem)

  @doc """
  Derive the `:RSAPublicKey` record (`{:RSAPublicKey, modulus, exponent}`) from
  an RSA private key record — the public half used to verify signatures.
  """
  @spec rsa_public_key(tuple()) :: tuple()
  def rsa_public_key(private_key) do
    {:RSAPublicKey, elem(private_key, 2), elem(private_key, 3)}
  end

  @doc """
  Encode an RSA key's public half as a SubjectPublicKeyInfo PEM — accepts the
  public record directly or a private one.
  """
  @spec rsa_public_key_pem(tuple()) :: binary()
  def rsa_public_key_pem({:RSAPublicKey, _modulus, _exponent} = public_key) do
    :public_key.pem_encode([:public_key.pem_entry_encode(:SubjectPublicKeyInfo, public_key)])
  end

  def rsa_public_key_pem(private_key),
    do: private_key |> rsa_public_key() |> rsa_public_key_pem()

  @doc """
  A fresh DKIM selector, e.g. `kiln2026073f9ea1b2` — month-stamped for humans,
  random-suffixed so every rotation gets a distinct DNS name (the old TXT
  record can stay up while mail signed with the old key is in transit).
  """
  @spec new_selector() :: String.t()
  def new_selector do
    stamp = Calendar.strftime(Date.utc_today(), "%Y%m")
    suffix = 4 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    "kiln#{stamp}#{suffix}"
  end

  @doc "Operator-facing description of a provider/PEM error."
  @spec describe_error(term()) :: String.t()
  def describe_error({:env_var_unset, var}), do: "environment variable #{var} is not set"
  def describe_error(:no_path_configured), do: "no file path configured"

  def describe_error({:unreadable, path, posix}),
    do: "cannot read #{path} (#{posix})"

  def describe_error(:pkcs8_unsupported),
    do:
      "PKCS#8 (\"BEGIN PRIVATE KEY\") is not supported — convert an RSA key with: " <>
        "openssl rsa -in key.pem -traditional -out key-pkcs1.pem"

  # `KilnCMS.Keys.Signing`
  def describe_error(:pkcs8_v2_unsupported),
    do:
      "the key file also carries a public key (PKCS#8 version 2), which is not supported — " <>
        "export the private key alone"

  def describe_error(:encrypted_key_unsupported),
    do: "the key file is encrypted with a passphrase, which is not supported"

  def describe_error(:rsa_key_unusable),
    do: "the RSA key file is damaged: what it signs doesn't verify — generate a new key"

  def describe_error(:unsupported_key_type), do: "not an RSA or ML-DSA-65 key"

  def describe_error(:ml_dsa_size_unsupported),
    do: "an ML-DSA key of another size — only ML-DSA-65 is supported"

  def describe_error(:ml_dsa_seed_missing),
    do:
      "the ML-DSA-65 key file has no seed, and it can't be recovered — generate a new key with: " <>
        "openssl genpkey -algorithm ML-DSA-65 -out key.pem"

  def describe_error(:ml_dsa_key_mismatch),
    do: "the ML-DSA-65 key file holds a seed and a key that don't belong together"

  def describe_error(:not_an_ml_dsa_private_key),
    do:
      "not an ML-DSA-65 private key — generate one with: " <>
        "openssl genpkey -algorithm ML-DSA-65 -out key.pem"

  def describe_error(:ml_dsa_unavailable),
    do: "this Erlang/OTP can't use ML-DSA-65 keys — it needs OTP 29.2 on OpenSSL 3.5"

  def describe_error(:invalid_pem), do: "not a valid PEM-encoded private key"
  def describe_error(:not_an_rsa_private_key), do: "not an RSA private key"
  def describe_error(:not_an_rsa_public_key), do: "not an RSA public key"
  def describe_error(:no_key_generated), do: "no key has been generated yet"
  def describe_error(:empty_secret), do: "the configured source exists but is empty"

  # Names the env var, not just the config key: this fires during a rotation,
  # and on a released image `:retired_keys` cannot be edited without a rebuild
  # (#608). Pointing an operator at the one route they can't take is how a
  # retired private half gets destroyed before its public half is registered.
  def describe_error({:unknown_key_id, key_id}),
    do:
      "signature was made by key #{key_id}, which is neither the active signing key " <>
        "nor registered as retired — add its public half to " <>
        "KILN_PROVENANCE_RETIRED_KEY_FILES (or :retired_keys) to keep verifying it"

  # Not the advice above: registering a revoked key's public half changes
  # nothing, and that is the point. What helps is a new signing key.
  def describe_error({:revoked_key_id, key_id}),
    do:
      "key #{key_id} is revoked (KILN_PROVENANCE_REVOKED_KEY_IDS or :revoked_key_ids), " <>
        "so it neither signs nor verifies; if it is the signing key, mount a new one " <>
        "with KILN_PROVENANCE_KEY_FILE"

  # A manifest `KilnCMS.Provenance.Verdict` can't settle, no key being at fault.
  def describe_error(:keys_unavailable),
    do: "the keys that would check the signature could not be read just now"

  def describe_error(:signature_required),
    do:
      "the manifest has no ML-DSA-65 signature and " <>
        "KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES is on — a manifest gets one when it is " <>
        "fired while there is an ML-DSA-65 key to sign with"

  def describe_error(:signature_not_checked),
    do:
      "KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES is on and this server can't check the " <>
        "manifest's ML-DSA-65 signature — it needs OTP 29.2 on OpenSSL 3.5"

  def describe_error(:decrypt_failed),
    do:
      "stored key cannot be decrypted (was SECRET_KEY_BASE rotated without mix kiln.vault.reencrypt?) — regenerate or switch provider"

  def describe_error(:unverified_stored_key),
    do: "the stored signing key is not one Kiln is known to have put there"

  def describe_error(:unconfirmed_mail_key),
    do: "Kiln can't confirm that it saved the mail signing key or where it comes from"

  # Deliberately neutral: this registry now serves mail, provenance and billing
  # secrets, so naming one of them here would print a mail message on the
  # billing settings page.
  def describe_error(:not_configured), do: "settings have not been initialised"

  # The value itself never appears: a key source set to the key material (a
  # PEM string where a provider tuple belongs) would otherwise be printed
  # wherever this sentence goes. Its shape is enough to fix it.
  def describe_error({:invalid_key_source, source}),
    do:
      "the configured key source #{source_shape(source)}, not a " <>
        ~s({:file, %{"path" => …}} or {:env, %{"var" => …}} source)

  def describe_error(:not_a_key_source),
    do:
      "the configured key source is not a " <>
        ~s({:file, %{"path" => …}} or {:env, %{"var" => …}} source)

  # Same rule for anything unforeseen: name the error's tag, never its terms.
  def describe_error(other), do: "key source error (#{error_tag(other)})"

  defp source_shape(source) when is_binary(source), do: "is a string"
  defp source_shape(source) when is_atom(source), do: "is the atom #{inspect(source)}"

  defp source_shape({provider, _config}) when is_atom(provider),
    do: "names the unknown provider #{inspect(provider)}"

  defp source_shape(_other), do: "has an unsupported shape"

  defp error_tag(reason) when is_atom(reason), do: inspect(reason)

  defp error_tag(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: inspect(elem(reason, 0))

  defp error_tag(_reason), do: "unrecognized"

  defp decode_rsa_private_key(pem) do
    case :public_key.pem_decode(pem) do
      [{:RSAPrivateKey, _der, :not_encrypted} = entry | _rest] ->
        {:ok, :public_key.pem_entry_decode(entry)}

      [{:PrivateKeyInfo, _der, _} | _rest] ->
        {:error, :pkcs8_unsupported}

      [] ->
        {:error, :invalid_pem}

      _other ->
        {:error, :not_an_rsa_private_key}
    end
  rescue
    # pem_decode/pem_entry_decode throw on garbage that vaguely resembles PEM.
    _e -> {:error, :invalid_pem}
  end
end
