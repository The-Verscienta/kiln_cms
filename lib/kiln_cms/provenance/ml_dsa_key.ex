defmodule KilnCMS.Provenance.MlDsaKey do
  @moduledoc """
  The ML-DSA-65 key that signs manifests beside the RSA one (#3829): which key
  it is, what state it is in, and generating, rotating and forgetting one.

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
  every surface alike. Revocation is read on every call. `state/0`, `rotate/2`
  and `forget/2` look for themselves instead, scope or not.
  """
  require Logger

  alias KilnCMS.Keys
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Provenance.Errors.SigningKeyRefused
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.SigningKey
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

  @typedoc """
  What `state/0` answers:

    * `:source`: `:mounted`, `:stored`, or `:none` when nothing is mounted and
      no stored key is active. `:stored`, with no `:key_id`, when the stored
      keys could not be read.
    * `:row_id`: the stored key's row, which `rotate/2` takes. `nil` for any
      other.
    * `:key_id`: as the key derives it, or for a stored one as its row has it.
      `nil` for a mounted key that can't be used.
    * `:problem`: what `status/0` says, or `nil` when the key signs.
    * `:revoked?`: whether `:key_id` is revoked. `:problem` names one thing, and
      a key can be revoked and unusable at once.
    * `:public_half`: for a stored key that was read, whether its public half
      passes `StoredKeys.check/1`. It says nothing of the private half. Whether
      the key's signatures verify also depends on the configuration:
      `verifies/4`.
    * `:rotation_refusal`: `rotation_refusal/0`.
  """
  @type state :: %{
          source: :mounted | :stored | :none,
          row_id: Ecto.UUID.t() | nil,
          key_id: String.t() | nil,
          problem: problem() | nil,
          revoked?: boolean(),
          public_half: :ok | :undecryptable | :mismatch | nil,
          rotation_refusal: SigningKeyRefused.reason() | nil
        }

  @typedoc """
  What `verifies/4` answers:

    * `:yes`: the key's signatures verify here, now and after a rotation.
    * `:signatures_only`: they do, but there is no usable RSA key, and a manifest
      needs its RSA signature too, or that key's revocation
      (`KilnCMS.Provenance.Verdict`). So this promises nothing for the content.
    * `:revoked`, `:mismatch`, `:undecryptable`: they don't, and this is why.
    * `:unsupported`: this runtime can't check them.
    * `:unavailable`: it could not be found out.
  """
  @type verifies ::
          :yes
          | :signatures_only
          | :revoked
          | :mismatch
          | :undecryptable
          | :unsupported
          | :unavailable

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

  defp stored, do: with({:ok, row} <- active_row(), do: open(row))

  defp active_row do
    # authorize?: false — signing has no actor of its own, as with
    # `KilnCMS.Provenance.stored_key/0`. The row goes no further than this
    # module.
    case KilnCMS.Firing.list_provenance_signing_keys(
           authorize?: false,
           query: [select: @columns, filter: [alg: @alg, status: :active]]
         ) do
      {:ok, []} -> {:error, :missing}
      {:ok, [row]} -> {:ok, row}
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
    with {:error, :decrypt_failed} <- Vault.unseal(encrypted), do: {:error, :undecryptable}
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
  Which key is the one to sign with, and all there is to say of it. For a page
  or a person: it carries no key material, and `fetch/0` is what signs.
  """
  @spec state() :: state()
  def state do
    case read_mounted() do
      nil -> stored_state(active_row())
      {:ok, %{key_id: key_id}} = mounted -> build_state(:mounted, %{key_id: key_id}, mounted, nil)
      {:error, _problem} = error -> build_state(:mounted, %{}, error, nil)
    end
  end

  defp stored_state({:ok, row}) do
    public_half = with {:ok, _public} <- StoredKeys.check(row), do: :ok
    build_state(:stored, row, open(row), public_half)
  end

  defp stored_state({:error, :missing} = error), do: build_state(:none, %{}, error, nil)
  defp stored_state({:error, _unread} = error), do: build_state(:stored, %{}, error, nil)

  defp build_state(source, key, resolved, public_half) do
    key_id = Map.get(key, :key_id)

    # As `resolve/0` has it: on such a runtime nothing else matters.
    resolved = if supported?(), do: resolved, else: {:error, :unsupported}

    %{
      source: source,
      row_id: Map.get(key, :id),
      key_id: key_id,
      problem: with(:available <- status(unless_revoked(resolved)), do: nil),
      revoked?: is_binary(key_id) and KeyRegistry.check_revoked(key_id) != :ok,
      public_half: with({:error, reason} <- public_half, do: reason),
      rotation_refusal: rotation_refusal()
    }
  end

  @doc """
  Whether what a key signed verifies here, or why not (`t:verifies/0`). `nil`
  without a key id.

  `public_half` is what `StoredKeys.check/1` said of the key's row, as in
  `t:state/0`. `additional` is `KeyRegistry.additional/0` and `rsa_status`
  `KilnCMS.Provenance.key_status/0`, for the caller to read once for many keys.

  A row whose own copy doesn't open still verifies if its public half is
  registered as retired. One that was changed outside Kiln is never vouched for:
  its id may be another key's.
  """
  @spec verifies(
          String.t() | nil,
          :ok | :undecryptable | :mismatch | nil,
          [KeyRegistry.additional_entry()],
          :available
          | {:revoked, String.t()}
          | :undecryptable
          | :unverified
          | :unconfirmed_mail_key
          | :missing
        ) :: verifies() | nil
  def verifies(nil, _public_half, _additional, _rsa_status), do: nil

  def verifies(key_id, public_half, additional, rsa_status) do
    cond do
      KeyRegistry.check_revoked(key_id) != :ok -> :revoked
      public_half == :mismatch -> :mismatch
      not supported?() -> :unsupported
      Enum.any?(additional, &(&1.key_id == key_id)) -> verifies_beside(rsa_status)
      public_half == :undecryptable -> :undecryptable
      true -> :unavailable
    end
  end

  # A valid ML-DSA-65 signature is enough beside an RSA key that is revoked
  # (`KilnCMS.Provenance.Verdict`), and not beside one that isn't held.
  defp verifies_beside(status)
       when status in [:missing, :undecryptable, :unverified, :unconfirmed_mail_key],
       do: :signatures_only

  defp verifies_beside(_available_or_revoked), do: :yes

  @doc """
  Why the stored key can't be rotated now, or `nil` when it can be. What
  `rotate/2` itself goes by, so a button that asks this offers what works.
  """
  @spec rotation_refusal() :: SigningKeyRefused.reason() | nil
  def rotation_refusal do
    case replaceable() do
      {:ok, _row} -> nil
      {:error, reason} -> reason
    end
  end

  @doc false
  # The active stored row, if it may be replaced. For `rotation_refusal/0` and
  # `SigningKey.Changes.CheckRotation`.
  @spec replaceable() :: {:ok, SigningKey.t()} | {:error, SigningKeyRefused.reason()}
  def replaceable do
    cond do
      not KilnCMS.Provenance.enabled?() -> {:error, :disabled}
      mounted?() -> {:error, :mounted}
      not supported?() -> {:error, :unsupported}
      true -> active_row()
    end
  end

  # One that is configured and can't be read counts: it is still the only key
  # considered.
  defp mounted?, do: Keys.fetch(:provenance_ml_dsa) != {:error, :not_configured}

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
  Replace the active stored key, whose row `row_id` must name, with a new one.
  `opts` go to the platform-admin action: `actor:`, and `context:` with the
  request (`KilnCMS.Security.Recorder.context/1`) for the security log.

  The old key's private half is erased, and its public half goes on verifying if
  it did before. In a `KeyRegistry.with_cache/1` scope that resolved the old key,
  `fetch/0` answers with it until the scope ends.

  An error is a `KilnCMS.Provenance.Errors.SigningKeyRefused`, whose `reason`
  says why, or Ash's own, `Ash.Error.Forbidden` among them. Nothing has changed
  then, except that after `:unavailable` one can't be sure.
  """
  @spec rotate(Ecto.UUID.t(), keyword()) :: {:ok, SigningKey.t()} | {:error, Exception.t()}
  def rotate(row_id, opts),
    do: change_row(fn -> KilnCMS.Firing.rotate_provenance_signing_key(row_id, opts) end)

  @doc """
  Delete a retired stored key whose sealed public half opens with none of the
  configured secrets. `opts` and errors as for `rotate/2`. A platform admin reads
  the rows with `KilnCMS.Firing.list_provenance_signing_keys/1`.
  """
  @spec forget(SigningKey.t(), keyword()) :: :ok | {:error, Exception.t()}
  def forget(%SigningKey{} = row, opts),
    do: change_row(fn -> KilnCMS.Firing.forget_provenance_signing_key(row, opts) end)

  defp change_row(fun) do
    with {:error, error} <- fun.() do
      case {SigningKeyRefused.reason(error), error} do
        {nil, %Ash.Error.Unknown{errors: errors}} ->
          log_failure(errors)
          refused(:unavailable)

        {nil, _refused_or_invalid} ->
          {:error, error}

        {reason, _error} ->
          refused(reason)
      end
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> refused(:unavailable)
  end

  # What the database said, as far as its first paragraph: the detail after it
  # can repeat the row that failed, with the sealed private half in it.
  defp log_failure(errors) do
    for %{error: "" <> text} <- errors do
      [said | _detail] = String.split(text, "\n\n", parts: 2)
      Logger.error("Provenance: changing a stored signing key failed: #{said}")
    end
  end

  defp refused(reason), do: {:error, SigningKeyRefused.exception(reason: reason)}

  @doc """
  Whether `row` can be forgotten: what `forget/2` itself goes by. It needs the
  row's `sealed_public_key`.
  """
  @spec forgettable?(SigningKey.t()) :: boolean()
  def forgettable?(%SigningKey{} = row),
    do: is_nil(SigningKey.Changes.CheckForgettable.refusal(row))

  @doc """
  The actor of an operator at a shell on the server
  (`KilnCMS.Release.rotate_provenance_signing_key/1` and
  `forget_provenance_signing_key/1`), admitted to `SigningKey`'s `:rotate` and
  `:forget`, to `Settings`' `:trust`, and to nothing else.
  """
  @spec shell() :: KilnCMS.SystemActor.t()
  def shell, do: KilnCMS.SystemActor.new(:release_provenance_keys)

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
        "and run mix kiln.vault.reencrypt. If the old secret is lost, " <>
        rotate_or_mount()

  def describe(:rejected),
    do:
      "The stored ML-DSA-65 provenance signing key signs nothing: its private half is missing, " <>
        "or its parts don't belong together, so the row was changed outside Kiln. Find out " <>
        "what changed it. To sign with ML-DSA-65 again, " <> rotate_or_mount()

  def describe(:unavailable),
    do: "The stored ML-DSA-65 provenance signing key could not be read from the database."

  def describe({:revoked, key_id}),
    do:
      "The ML-DSA-65 provenance signing key #{key_id} is revoked, so it signs nothing. To sign " <>
        "with ML-DSA-65 again, " <> if(mounted?(), do: mount() <> ".", else: rotate_or_mount())

  def describe({:unreadable, reason}),
    do:
      "The mounted ML-DSA-65 provenance signing key (KILN_PROVENANCE_ML_DSA_KEY_FILE or " <>
        ":ml_dsa_signing_key) can't be used, and no other key signs in its place: " <>
        Keys.describe_error(reason) <> "."

  def describe(:unsupported),
    do: "No manifest gets an ML-DSA-65 signature: #{Keys.describe_error(:ml_dsa_unavailable)}."

  # With no argument it says what to do and changes nothing.
  defp rotate_or_mount,
    do:
      "rotate the key (bin/kiln_cms rpc " <>
        "'KilnCMS.Release.rotate_provenance_signing_key()' says how), or " <> mount() <> "."

  defp mount, do: "mount a new key with KILN_PROVENANCE_ML_DSA_KEY_FILE"
end
