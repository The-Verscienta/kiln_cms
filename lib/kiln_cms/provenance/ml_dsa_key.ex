defmodule KilnCMS.Provenance.MlDsaKey do
  @moduledoc """
  The ML-DSA-65 key that signs manifests beside the RSA one (#3829): which key
  it is, what state it is in, and generating one.

  ## Which key

  A key mounted with `KILN_PROVENANCE_ML_DSA_KEY_FILE` (`:ml_dsa_signing_key`)
  wins, and is the only one considered while it is configured. If it can't be
  read, isn't an ML-DSA-65 key or is revoked, that is what `status/0` says. The
  stored key does not sign in its place, and none is generated.

  With nothing mounted it is the active `KilnCMS.Provenance.SigningKey` row,
  if:

    * the row passes the check `KilnCMS.Provenance.StoredKeys` makes of its
      public half; and
    * its private half decrypts, and the public key derived from that is the
      sealed one. The seal doesn't cover the private half, so without this a
      row altered in the database could sign under a key id that doesn't
      verify it.

  ## Resolved once per scope

  Nothing here is cached beyond a `KilnCMS.Provenance.KeyRegistry.with_cache/1`
  scope: decrypting and expanding a key takes well under a millisecond. Inside
  a scope `fetch/0` resolves once and keeps a failure too, so one fire signs
  every surface alike. Revocation is read on every call.
  """
  alias KilnCMS.Keys
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.StoredKeys

  @alg "ml-dsa-65"
  @columns [
    :id,
    :alg,
    :key_id,
    :public_key_pem,
    :sealed_public_key,
    :private_key_encrypted,
    :status
  ]

  @typedoc "The private key, and the id its signatures name it by."
  @type signing_key :: %{key_id: String.t(), private_key: Signing.PrivateKey.t()}

  @typedoc """
  Why there is no key to sign with:

    * `:missing`: nothing is mounted, and a successful read showed no active
      stored key. The only state in which generating one helps.
    * `:undecryptable`: `SECRET_KEY_BASE` doesn't open the stored key.
    * `:rejected`: the stored key's parts don't belong together, or its private
      half is gone.
    * `:unavailable`: the stored key could not be read, so it may well be fine.
    * `{:revoked, key_id}`: the key that would sign is revoked.
    * `{:unreadable, reason}`: the mounted key can't be used. `reason` is for
      `KilnCMS.Keys.describe_error/1`.
    * `:unsupported`: this runtime has no ML-DSA-65.
  """
  @type problem ::
          :missing
          | :undecryptable
          | :rejected
          | :unavailable
          | {:revoked, String.t()}
          | {:unreadable, term()}
          | :unsupported

  @doc """
  The key to sign with and its id, resolved together, or why there is none.
  """
  @spec fetch() :: {:ok, signing_key()} | {:error, problem()}
  def fetch, do: KeyRegistry.cached({__MODULE__, :signing}, &resolve/0) |> unless_revoked()

  @doc "`:available`, or why `fetch/0` has no key."
  @spec status() :: :available | problem()
  def status, do: status(fetch())

  defp status({:ok, _key}), do: :available
  defp status({:error, problem}), do: problem

  defp unless_revoked({:ok, %{key_id: key_id}} = resolved) do
    case KeyRegistry.check_revoked(key_id) do
      :ok -> resolved
      {:error, {:revoked_key_id, key_id}} -> {:error, {:revoked, key_id}}
    end
  end

  defp unless_revoked({:error, _problem} = error), do: error

  defp resolve do
    if supported?(), do: mounted() || stored(), else: {:error, :unsupported}
  end

  @doc """
  The mounted key whatever its revocation, or `nil` when none is configured.
  `KilnCMS.Provenance.KeyRegistry` publishes it from here.
  """
  @spec mounted() :: {:ok, signing_key()} | {:error, {:unreadable, term()} | :unsupported} | nil
  def mounted do
    # Only a read that worked is kept, for the reason `KeyRegistry.current/0`'s
    # is: a sweep retries it. `fetch/0` keeps a failure on top of this.
    KeyRegistry.cached({__MODULE__, :mounted}, &read_mounted/0, &match?({:ok, _key}, &1))
  end

  defp read_mounted do
    with {:ok, pem} <- Keys.fetch(:provenance_ml_dsa),
         true <- supported?(),
         {:ok, %{type: :mldsa65} = private_key} <- Signing.private_from_pem(pem) do
      {:ok, signing_key(private_key)}
    else
      {:error, :not_configured} -> nil
      false -> {:error, :unsupported}
      {:error, :ml_dsa_unavailable} -> {:error, :unsupported}
      {:ok, _rsa} -> {:error, {:unreadable, :not_an_ml_dsa_private_key}}
      {:error, reason} -> {:error, {:unreadable, mounted_reason(reason)}}
    end
  end

  # What the RSA parser says of a file that holds no RSA key, or one it would
  # have converted, is wrong advice here.
  defp mounted_reason(reason)
       when reason in [
              :invalid_pem,
              :not_an_rsa_private_key,
              :pkcs8_unsupported,
              :rsa_key_unusable,
              :unsupported_key_type
            ],
       do: :not_an_ml_dsa_private_key

  # The source as configured may be the key itself, pasted where a source goes,
  # and a status is something an operator prints.
  defp mounted_reason({:invalid_key_source, _source}), do: :not_a_key_source
  defp mounted_reason(reason), do: reason

  defp stored do
    # authorize?: false — signing has no actor of its own, as with
    # `KilnCMS.Provenance.stored_key/0`. The row goes no further than this
    # module.
    case KilnCMS.Firing.list_provenance_signing_keys(
           authorize?: false,
           query: [select: @columns, filter: [alg: @alg, status: :active]]
         ) do
      {:ok, []} -> {:error, :missing}
      {:ok, [row]} -> open(row)
      {:error, _reason} -> {:error, :unavailable}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :unavailable}
  end

  defp open(row) do
    with {:ok, public} <- StoredKeys.check(row),
         {:ok, pem} <- private_pem(row.private_key_encrypted),
         {:ok, %{public: ^public} = private_key} <- Signing.private_from_pem(pem) do
      {:ok, signing_key(private_key)}
    else
      {:error, :undecryptable} -> {:error, :undecryptable}
      {:error, :ml_dsa_unavailable} -> {:error, :unsupported}
      _parts_that_differ -> {:error, :rejected}
    end
  end

  defp private_pem(nil), do: {:error, :erased}

  defp private_pem(encrypted) do
    with {:error, :decrypt_failed} <- Vault.decrypt(encrypted), do: {:error, :undecryptable}
  end

  defp signing_key(private_key) do
    %{
      key_id: private_key.public |> Signing.spki_b64() |> KeyRegistry.key_id(),
      private_key: private_key
    }
  end

  # `:supported?` is for tests, which stand in for a runtime of the other kind.
  defp supported? do
    case Application.get_env(:kiln_cms, __MODULE__, [])[:supported?] do
      nil -> Signing.can_sign?(:mldsa65)
      supported? -> supported?
    end
  end

  @doc """
  Generate the stored key. For a caller that has just seen `:missing`; `opts`
  go to the platform-admin action (`actor:`, or `authorize?: false`).

  Only one key can be active, so of two callers at once one is refused by the
  index. That is `{:ok, :exists}` when the key that is there can sign, and
  `{:error, problem}` when it can't.
  """
  @spec generate(keyword()) ::
          {:ok, :generated | :exists} | {:error, problem() | Exception.t()}
  def generate(opts) do
    case insert(opts) do
      {:ok, _row} -> {:ok, :generated}
      {:error, error} -> after_refusal(error)
    end
  end

  defp insert(opts) do
    KilnCMS.Firing.generate_provenance_signing_key(opts)
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :unavailable}
  end

  # Resolved again rather than through `fetch/0`, which in a scope would answer
  # with the `:missing` from before.
  defp after_refusal(error) do
    case resolve() |> unless_revoked() |> status() do
      :available -> {:ok, :exists}
      # No key stands in the way, so the refusal had another reason.
      :missing -> {:error, error}
      problem -> {:error, problem}
    end
  end

  @doc """
  The boot report, as `{source, message}` pairs for
  `KilnCMS.Config.Report.warn/2`: the ML-DSA-65 key that would sign is revoked,
  or the mounted one can't be used. A runtime without ML-DSA-65 is reported only
  to an operator who mounted a key.
  """
  @spec boot_report() :: [{String.t(), String.t()}]
  def boot_report do
    case status() do
      {:revoked, _key_id} = problem ->
        [{"provenance_ml_dsa_key_revoked", describe(problem)}]

      {:unreadable, _reason} = problem ->
        [{"provenance_ml_dsa_key_unreadable", describe(problem)}]

      :unsupported ->
        if Keys.fetch(:provenance_ml_dsa) == {:error, :not_configured},
          do: [],
          else: [{"provenance_ml_dsa_key_unsupported", describe(:unsupported)}]

      _other ->
        []
    end
  end

  @doc """
  An operator-facing sentence on a problem, or on an error from `generate/1`,
  with the way out where there is one. Never holds key material.
  """
  @spec describe(problem() | Exception.t()) :: String.t()
  def describe(error) when is_exception(error), do: Exception.message(error)

  def describe(:missing),
    do:
      "No ML-DSA-65 provenance signing key has been generated yet. Kiln makes one about ten " <>
        "minutes after it starts, unless one is mounted with KILN_PROVENANCE_ML_DSA_KEY_FILE."

  def describe(:undecryptable),
    do:
      "The stored ML-DSA-65 provenance signing key can't be decrypted with SECRET_KEY_BASE, so " <>
        "it signs nothing. If that was rotated, set PREVIOUS_SECRET_KEY_BASE to the old secret " <>
        "and run mix kiln.vault.reencrypt. Otherwise " <> mount()

  def describe(:rejected),
    do:
      "The stored ML-DSA-65 provenance signing key signs nothing: its private half is missing, " <>
        "or its parts don't belong together, so the row was changed outside Kiln. To sign " <>
        "with ML-DSA-65 again, " <> mount()

  def describe(:unavailable),
    do: "The stored ML-DSA-65 provenance signing key could not be read from the database."

  def describe({:revoked, key_id}),
    do:
      "The ML-DSA-65 provenance signing key #{key_id} is revoked, so it signs nothing. To sign " <>
        "with ML-DSA-65 again, " <> mount()

  def describe({:unreadable, reason}),
    do:
      "The mounted ML-DSA-65 provenance signing key (KILN_PROVENANCE_ML_DSA_KEY_FILE or " <>
        ":ml_dsa_signing_key) can't be used, and no other key signs in its place: " <>
        Keys.describe_error(reason) <> "."

  def describe(:unsupported),
    do: "No manifest gets an ML-DSA-65 signature: #{Keys.describe_error(:ml_dsa_unavailable)}."

  defp mount, do: "mount a new key with KILN_PROVENANCE_ML_DSA_KEY_FILE."
end
