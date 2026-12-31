defmodule KilnCMS.Mail.KeySource do
  @moduledoc """
  Where the DKIM key in `KilnCMS.Mail.Settings` comes from, and whether Kiln saved
  that.

  `sealed_dkim_source` holds, sealed (`KilnCMS.Keys.Vault.seal/1`), what the row's
  other columns say in the clear: the provider, its config and the public key. For the
  database provider it also holds the private key, which is nowhere else.
  A row is *confirmed* when the seal opens and says the same as those columns.

  ## Two callers, two rules

    * Outgoing mail (`fetch/1`) signs with whatever the row names. A signature by
      another key fails at the receiver, as the DNS record is the operator's, and
      refusing it would only send the mail unsigned.
    * Content signing (`signing_key: :dkim`) goes through `fetch_confirmed/1`, and
      uses nothing that isn't confirmed: Kiln itself publishes that public key.

  ## A row from before that

  Releases up to 1.19.0 kept the private key in `dkim_private_key_encrypted`, encrypted
  like every other secret, and sealed no source. Kiln never seals one by itself. It is
  confirmed by rotating it, or by an operator who has checked the key's id
  (`KilnCMS.Release.trust_dkim_key/1`).

  ## A file or a variable

  Saving one in the console doesn't confirm it: whoever can write to the database can
  make themselves a platform admin, and a file can be one they uploaded. That takes the
  same command, from a shell on the server. A key Kiln generates needs nothing, since
  nobody else has seen it.

  ## What a seal doesn't say

  That it is the latest one. An older seal put back is confirmed again, so a key that
  leaked has to be revoked as well as rotated (`KilnCMS.Provenance.KeyRegistry`).
  """
  alias KilnCMS.Keys
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Mail.Settings
  alias KilnCMS.Provenance.KeyRegistry

  @kind "mail_key_source"

  @type status :: :none | :confirmed | :unconfirmed | :undecryptable

  @doc """
  The attributes that store a key's source, sealed. `pem` is kept only for the database
  provider.
  """
  @spec confirmed(:database | :env | :file, map(), binary()) :: {:ok, map()} | {:error, term()}
  def confirmed(provider, config, pem) do
    with {:ok, public_key} <- Keys.rsa_public_key_b64(pem) do
      source = %{
        "kind" => @kind,
        "provider" => to_string(provider),
        "config" => config,
        "public_key" => public_key
      }

      source = if provider == :database, do: Map.put(source, "pem", pem), else: source

      {:ok,
       %{
         dkim_key_provider: provider,
         dkim_key_provider_config: config,
         dkim_public_key: public_key,
         dkim_private_key_encrypted: nil,
         sealed_dkim_source: source |> Jason.encode!() |> Vault.seal()
       }}
    end
  end

  @doc """
  The attributes that point the row at a file or a variable, which stays confirmed only
  if `settings` is, for that same source. The key in it may be another by now: it is the
  operator's file.
  """
  @spec pointed(Settings.t(), :env | :file, map(), binary()) :: {:ok, map()} | {:error, term()}
  def pointed(settings, provider, config, pem) do
    same? =
      settings.dkim_key_provider == provider and
        (settings.dkim_key_provider_config || %{}) == config

    with {:ok, attributes} <- confirmed(provider, config, pem) do
      if same? and status(settings) == :confirmed,
        do: {:ok, attributes},
        else: {:ok, %{attributes | sealed_dkim_source: nil}}
    end
  end

  @doc "The private key PEM the row names, confirmed or not. For signing mail."
  @spec fetch(Settings.t()) :: {:ok, binary()} | {:error, term()}
  def fetch(%{dkim_key_provider: :database} = settings) do
    case {settings.dkim_private_key_encrypted, open(settings.sealed_dkim_source)} do
      # An earlier release put this one there, after a rollback if there is a seal too.
      {encrypted, _source} when is_binary(encrypted) -> Vault.decrypt(encrypted)
      {nil, {:ok, %{"pem" => pem}}} when is_binary(pem) -> {:ok, pem}
      {nil, {:error, :decrypt_failed}} -> {:error, :decrypt_failed}
      {nil, _none_or_a_pointer} -> {:error, :no_key_generated}
    end
  end

  def fetch(settings),
    do: Keys.provider!(settings.dkim_key_provider).fetch(settings.dkim_key_provider_config || %{})

  @doc """
  The private key PEM the row names, if the row is confirmed. For signing content.
  `{:error, :unconfirmed_mail_key}` when it isn't.
  """
  @spec fetch_confirmed(Settings.t()) :: {:ok, binary()} | {:error, term()}
  def fetch_confirmed(settings) do
    case status(settings) do
      :confirmed -> fetch(settings)
      :unconfirmed -> {:error, :unconfirmed_mail_key}
      :undecryptable -> {:error, :decrypt_failed}
      :none -> {:error, :no_key_generated}
    end
  end

  @doc """
  Whether the row is confirmed. `:undecryptable` is a stored key that no configured
  secret opens, and `:none` a row with no key.
  """
  @spec status(Settings.t()) :: status()
  def status(settings) do
    if confirmed?(settings), do: :confirmed, else: unconfirmed(settings)
  end

  defp unconfirmed(%{dkim_key_provider: :database} = settings) do
    case fetch(settings) do
      {:ok, _pem} -> :unconfirmed
      {:error, :decrypt_failed} -> :undecryptable
      {:error, _none} -> :none
    end
  end

  defp unconfirmed(_pointer), do: :unconfirmed

  defp confirmed?(settings) do
    with nil <- settings.dkim_private_key_encrypted,
         {:ok, source} <- open(settings.sealed_dkim_source) do
      source["provider"] == to_string(settings.dkim_key_provider) and
        source["config"] == (settings.dkim_key_provider_config || %{}) and
        source["public_key"] == settings.dkim_public_key and
        is_binary(source["pem"]) == (settings.dkim_key_provider == :database)
    else
      _not_sealed -> false
    end
  end

  @doc """
  The key the row names, confirmed or not, and its id worked out from the key itself.
  For showing and confirming it, never for signing.
  """
  @spec identify(Settings.t()) ::
          {:ok, %{pem: binary(), key_id: String.t()}} | {:error, term()}
  def identify(settings) do
    with {:ok, pem} <- fetch(settings),
         {:ok, %{type: :rsa, public: public}} <- private(pem) do
      {:ok, %{pem: pem, key_id: public |> Signing.spki_b64() |> KeyRegistry.key_id()}}
    end
  end

  defp private(pem) do
    case Signing.private_from_pem(pem) do
      {:ok, %{type: :rsa}} = rsa -> rsa
      {:ok, _other} -> {:error, :not_an_rsa_private_key}
      {:error, _reason} = error -> error
    end
  end

  defp open(nil), do: :none

  # A seal made for another column (a content-signing key) opens here too, and isn't
  # one of these.
  defp open(sealed) do
    with {:ok, json} <- Vault.unseal(sealed) do
      case Jason.decode(json) do
        {:ok, %{"kind" => @kind} = source} -> {:ok, source}
        _another -> :none
      end
    end
  end
end
