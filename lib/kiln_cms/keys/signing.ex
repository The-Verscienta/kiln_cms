defmodule KilnCMS.Keys.Signing do
  @moduledoc """
  Signing keys of either type Kiln can hold: RSA, and ML-DSA-65, the
  post-quantum signature NIST standardised as FIPS 204 (#3828).

  A key is generated or read from a PEM here, and `sign/2` and `verify/3` pick
  the algorithm from the key's own type. Provenance manifests are what is signed
  with both (`KilnCMS.Provenance.manifest_for/2`, #3829). DKIM, federation and
  governance take RSA only and go on calling the `rsa_*` functions of
  `KilnCMS.Keys`, which refuse anything else.

  ## The ML-DSA-65 file

  OTP's `:public_key` writes and reads the standard forms (PKCS#8 and
  SubjectPublicKeyInfo, RFC 9881), so there is no key encoding of Kiln's own.

  A private key is written as its 32-byte seed, the form the RFC recommends,
  and everything else is derived from the seed. A file that is read may hold:

    * the seed: used;
    * the seed and the expanded key, as `openssl genpkey` writes: refused
      unless the seed expands to that very key;
    * the expanded key alone: refused. The seed can't be recovered from it, so
      Kiln could not write it back in the form it keeps.

  A file that carries its public key as well (PKCS#8 version 2) is refused:
  OTP hands that half back unchecked, and it could belong to another key. So
  are the other ML-DSA sizes, and an encrypted file.

  ## The two signatures differ

  RSA (PKCS#1 v1.5 over SHA-256) signs the same bytes the same way every time.
  ML-DSA-65 is randomised, so signing twice gives two valid signatures. Keep
  one that has to stay the same.

  ML-DSA signatures use the empty context string. One made with another
  context doesn't verify, so changing it would strand every earlier signature.

  ## A runtime without it

  Deriving a key from its seed needs OTP 29.2 on OpenSSL 3.5. Elsewhere the
  answer is `{:error, :ml_dsa_unavailable}`. That says nothing about a
  signature, so don't report it as a bad one.

  No error here holds any part of a key. OTP's exceptions can, so they are
  dropped rather than logged or raised again.
  """

  alias KilnCMS.Keys

  defmodule PrivateKey do
    @moduledoc """
    A private key with its public half. `inspect/1` shows only the type, so a
    crash report doesn't print the key.
    """
    @derive {Inspect, only: [:type]}
    @enforce_keys [:type, :secret, :public]
    defstruct [:type, :secret, :public]

    @type t :: %__MODULE__{
            type: KilnCMS.Keys.Signing.type(),
            secret: tuple() | binary(),
            public: KilnCMS.Keys.Signing.public()
          }
  end

  @type type :: :rsa | :mldsa65
  @type public :: {:rsa, tuple()} | {:mldsa65, binary()}

  @seed_bytes 32
  @public_key_bytes 1952
  @signature_bytes 3309

  @doc "A new key: RSA-2048, or ML-DSA-65."
  @spec generate(type()) :: {:ok, PrivateKey.t()} | {:error, term()}
  def generate(:rsa), do: private_from_pem(Keys.generate_rsa_pem())
  def generate(:mldsa65), do: @seed_bytes |> :crypto.strong_rand_bytes() |> from_seed()

  @doc """
  The private key as a PEM: PKCS#1 for RSA (`BEGIN RSA PRIVATE KEY`), PKCS#8
  holding the seed for ML-DSA-65 (`BEGIN PRIVATE KEY`).
  """
  @spec private_to_pem(PrivateKey.t()) :: binary()
  def private_to_pem(%PrivateKey{type: :rsa, secret: record}), do: pem(:RSAPrivateKey, record)

  def private_to_pem(%PrivateKey{type: :mldsa65, secret: seed}),
    do: pem(:PrivateKeyInfo, {:"ML-DSAPrivateKey", :mldsa65, seed, <<>>})

  @doc """
  Read a private key. RSA must be PKCS#1, as for DKIM; see the moduledoc for
  which ML-DSA-65 files are taken.
  """
  @spec private_from_pem(binary()) :: {:ok, PrivateKey.t()} | {:error, term()}
  def private_from_pem(pem) when is_binary(pem) do
    case first_entry(pem) do
      {:PrivateKeyInfo, _der, :not_encrypted} = entry ->
        entry |> decode() |> private_from_pkcs8()

      {_type, _der, cipher} when cipher != :not_encrypted ->
        {:error, :encrypted_key_unsupported}

      _rsa_or_nothing ->
        with {:ok, record} <- Keys.rsa_private_key(pem), do: from_rsa(record)
    end
  end

  @doc """
  Read a public key from a PEM holding either half, like
  `KilnCMS.Keys.rsa_public_key_from_pem/1`.
  """
  @spec public_from_pem(binary()) :: {:ok, public()} | {:error, term()}
  def public_from_pem(pem) when is_binary(pem) do
    case first_entry(pem) do
      {:SubjectPublicKeyInfo, _der, :not_encrypted} = entry ->
        with {:ok, public} <- entry |> decode() |> public_from_spki(),
             do: same_file(public, entry)

      {:RSAPublicKey, _der, :not_encrypted} ->
        with {:ok, record} <- Keys.rsa_public_key_from_pem(pem), do: {:ok, {:rsa, record}}

      _private_or_nothing ->
        with {:ok, %PrivateKey{public: public}} <- private_from_pem(pem), do: {:ok, public}
    end
  end

  @doc "The public half as a PEM (`BEGIN PUBLIC KEY`)."
  @spec public_to_pem(public()) :: binary()
  def public_to_pem({:rsa, record}), do: Keys.rsa_public_key_pem(record)
  def public_to_pem({:mldsa65, _key} = public), do: pem(:SubjectPublicKeyInfo, record(public))

  @doc """
  Base64 of the public half's SubjectPublicKeyInfo DER, which a key's id is
  the hash of (`KilnCMS.Provenance.KeyRegistry.key_id/1`).
  """
  @spec spki_b64(public()) :: String.t()
  def spki_b64({:rsa, record}), do: Keys.rsa_public_key_der_b64(record)

  def spki_b64({:mldsa65, _key} = public) do
    {:SubjectPublicKeyInfo, der, :not_encrypted} =
      :public_key.pem_entry_encode(:SubjectPublicKeyInfo, record(public))

    Base.encode64(der)
  end

  @doc "The algorithm's name in a manifest."
  @spec alg(PrivateKey.t() | public() | type()) :: String.t()
  def alg(%PrivateKey{type: type}), do: alg(type)
  def alg({type, _key}), do: alg(type)
  def alg(:rsa), do: "rsa-sha256"
  def alg(:mldsa65), do: "ml-dsa-65"

  @doc "Whether this runtime can check a signature by this type of key."
  @spec can_verify?(type()) :: boolean()
  def can_verify?(:rsa), do: true
  def can_verify?(:mldsa65), do: :mldsa65 in :crypto.supports(:public_keys)

  @doc """
  Whether this runtime can sign with this type of key. More than
  `can_verify?/1` asks: before OTP 29.2 a key can't be derived from its seed.
  """
  @spec can_sign?(type()) :: boolean()
  def can_sign?(:rsa), do: true

  def can_sign?(:mldsa65),
    do: can_verify?(:mldsa65) and match?({:ok, _key}, expand(<<0::size(@seed_bytes)-unit(8)>>))

  @doc "Sign `payload`. The result is raw bytes: 3309 of them for ML-DSA-65."
  @spec sign(PrivateKey.t(), binary()) :: {:ok, binary()} | {:error, term()}
  def sign(%PrivateKey{type: :rsa, secret: record}, payload) when is_binary(payload),
    do: rsa_sign(record, payload)

  def sign(%PrivateKey{type: :mldsa65, secret: seed}, payload) when is_binary(payload),
    do: ml_dsa(fn -> :crypto.sign(:mldsa65, :none, payload, {:seed, seed}) end)

  @doc """
  Whether `signature` is this key's over `payload`. An error means the check
  could not be made, which is not the same as a signature that is wrong.
  """
  @spec verify(public(), binary(), binary()) :: {:ok, boolean()} | {:error, term()}
  def verify({:rsa, record}, payload, signature)
      when is_binary(payload) and is_binary(signature),
      do: {:ok, :public_key.verify(payload, :sha256, signature, record)}

  def verify({:mldsa65, key}, payload, signature)
      when is_binary(payload) and byte_size(key) == @public_key_bytes and
             byte_size(signature) == @signature_bytes,
      do: ml_dsa(fn -> :crypto.verify(:mldsa65, :none, payload, signature, key) end)

  def verify({:mldsa65, key}, payload, signature)
      when is_binary(payload) and byte_size(key) == @public_key_bytes and is_binary(signature),
      do: {:ok, false}

  ## RSA

  # A damaged file can still parse. Signing with it would raise, or give
  # signatures that never verify under the key id Kiln publishes, so a key is
  # tried once as it is read.
  defp from_rsa(record) do
    public = {:rsa, Keys.rsa_public_key(record)}

    with {:ok, signature} <- rsa_sign(record, "kiln"),
         {:ok, true} <- verify(public, "kiln", signature) do
      {:ok, %PrivateKey{type: :rsa, secret: record, public: public}}
    else
      _unusable -> {:error, :rsa_key_unusable}
    end
  end

  defp rsa_sign(record, payload) do
    {:ok, :public_key.sign(payload, :sha256, record)}
  rescue
    _error -> {:error, :rsa_key_unusable}
  end

  ## ML-DSA

  defp from_seed(seed) do
    with {:ok, {public, _expanded}} <- expand(seed), do: {:ok, from_seed(seed, public)}
  end

  defp from_seed(seed, public),
    do: %PrivateKey{type: :mldsa65, secret: seed, public: {:mldsa65, public}}

  defp expand(seed), do: ml_dsa(fn -> :crypto.generate_key(:mldsa65, [], {:seed, seed}) end)

  # `:crypto` raises when it lacks the algorithm, or before OTP 29.2 the seed
  # form. Every length was checked first, so nothing else is left to raise. The
  # exception can hold the key, so it goes no further.
  defp ml_dsa(fun) do
    {:ok, fun.()}
  rescue
    _error in [ErlangError, ArgumentError] -> {:error, :ml_dsa_unavailable}
  end

  defp private_from_pkcs8({:"ML-DSAPrivateKey", :mldsa65, seed, <<>>})
       when byte_size(seed) == @seed_bytes,
       do: from_seed(seed)

  defp private_from_pkcs8({:"ML-DSAPrivateKey", :mldsa65, <<>>, _expanded}),
    do: {:error, :ml_dsa_seed_missing}

  defp private_from_pkcs8({:"ML-DSAPrivateKey", :mldsa65, seed, expanded})
       when byte_size(seed) == @seed_bytes do
    with {:ok, {public, derived}} <- expand(seed) do
      if same?(derived, expanded),
        do: {:ok, from_seed(seed, public)},
        else: {:error, :ml_dsa_key_mismatch}
    end
  end

  defp private_from_pkcs8({:"ML-DSAPrivateKey", type, _seed, _expanded})
       when type in [:mldsa44, :mldsa87],
       do: {:error, :ml_dsa_size_unsupported}

  # What `Keys.rsa_private_key/1` answers for an RSA key in PKCS#8.
  defp private_from_pkcs8(record) when elem(record, 0) == :RSAPrivateKey,
    do: {:error, :pkcs8_unsupported}

  defp private_from_pkcs8(record) when elem(record, 0) == :OneAsymmetricKey,
    do: {:error, :pkcs8_v2_unsupported}

  defp private_from_pkcs8({:invalid}), do: {:error, :invalid_pem}
  defp private_from_pkcs8(_other), do: {:error, :unsupported_key_type}

  # OTP drops the file's algorithm parameters, and reads an RSA-PSS key as a
  # plain RSA one. Such a file would get another key id here than it does
  # anywhere else, so only one that is written back byte for byte is taken.
  defp same_file(public, {:SubjectPublicKeyInfo, der, :not_encrypted}) do
    if Base.decode64!(spki_b64(public)) == der,
      do: {:ok, public},
      else: {:error, :unsupported_key_type}
  end

  defp public_from_spki({:RSAPublicKey, _modulus, _exponent} = record), do: {:ok, {:rsa, record}}

  defp public_from_spki({:"ML-DSAPublicKey", :mldsa65, key})
       when byte_size(key) == @public_key_bytes,
       do: {:ok, {:mldsa65, key}}

  defp public_from_spki({:"ML-DSAPublicKey", :mldsa65, _wrong_length}), do: {:error, :invalid_pem}
  defp public_from_spki({:"ML-DSAPublicKey", _, _}), do: {:error, :ml_dsa_size_unsupported}
  defp public_from_spki({:invalid}), do: {:error, :invalid_pem}
  defp public_from_spki(_other), do: {:error, :unsupported_key_type}

  defp record({:mldsa65, key}), do: {:"ML-DSAPublicKey", :mldsa65, key}

  defp same?(a, b), do: byte_size(a) == byte_size(b) and :crypto.hash_equals(a, b)

  ## PEM

  defp pem(type, record),
    do: :public_key.pem_encode([:public_key.pem_entry_encode(type, record)])

  # OTP raises on an encrypted file whose cipher it doesn't know.
  defp first_entry(pem) do
    pem |> :public_key.pem_decode() |> List.first()
  rescue
    _error ->
      if pem =~ "-----BEGIN ENCRYPTED PRIVATE KEY-----", do: {:PrivateKeyInfo, <<>>, :unknown}
  end

  # OTP raises on DER it can't read, with the DER in the exception.
  defp decode(entry) do
    case :public_key.pem_entry_decode(entry) do
      record when is_tuple(record) -> record
      _other -> {:invalid}
    end
  rescue
    _error -> {:invalid}
  end
end
