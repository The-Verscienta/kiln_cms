defmodule KilnCMS.Backups.Crypt.XWing do
  @moduledoc """
  The `mlkem768x25519` recipient stanza of age (#2224): the file key sealed
  with HPKE base mode ([RFC 9180][rfc9180] §6.1) over the MLKEM768-X25519
  hybrid KEM, also known as X-Wing.

  Parameters, as the [age specification][age] fixes them:

    * KEM: MLKEM768-X25519 (`0x647a`), from [draft-ietf-hpke-pq-03][hpkepq]
      §4 and [filippo.io/hpke][hpkego];
    * KDF: HKDF-SHA256 (`0x0001`);
    * AEAD: ChaCha20Poly1305 (`0x0003`);
    * `info = "age-encryption.org/mlkem768x25519"`, `aad = ""`.

  ## The KEM

    * A private key is a 32-byte seed. SHAKE256 of it gives 96 bytes: the
      ML-KEM-768 seed `d ‖ z` (64), then the X25519 private key (32).
    * The public key is the ML-KEM encapsulation key (1184 bytes) followed by
      the X25519 public key (32): 1216 bytes.
    * `enc` is the ML-KEM ciphertext (1088 bytes) followed by an ephemeral
      X25519 public key (32): 1120 bytes.
    * The shared secret is `SHA3-256(ss_ML-KEM ‖ ss_X25519 ‖ ct_X25519 ‖
      pk_X25519 ‖ "\\.//^\\")`.

  An all-zero X25519 shared secret (a low-order or identity point in `enc`) is
  refused, as the reference implementation refuses it.

  Every primitive is OTP's `:crypto` (ADR 0109): ML-KEM-768 encapsulation and
  decapsulation, X25519, SHAKE256, SHA3-256, HMAC-SHA256 and
  ChaCha20-Poly1305. Only the seed expansion is Kiln's own
  (`KilnCMS.Backups.Crypt.MLKEM768`).

  [rfc9180]: https://www.rfc-editor.org/rfc/rfc9180.html
  [age]: https://c2sp.org/age
  [hpkepq]: https://datatracker.ietf.org/doc/html/draft-ietf-hpke-pq-03
  [hpkego]: https://filippo.io/hpke-pq
  """

  alias KilnCMS.Backups.Crypt.MLKEM768

  @kem_id 0x647A
  @kdf_id 0x0001
  @aead_id 0x0003
  @suite_id "HPKE" <> <<@kem_id::16, @kdf_id::16, @aead_id::16>>
  @label "\\.//^\\"
  @info "age-encryption.org/mlkem768x25519"

  @mlkem_ek 1184
  @mlkem_ct 1088
  @x25519 32

  @public_key_size @mlkem_ek + @x25519
  @enc_size @mlkem_ct + @x25519

  defmodule PrivateKey do
    @moduledoc false
    # The expanded key pair of one identity. `seed` is the identity itself.
    @enforce_keys [:seed, :mlkem_dk, :x25519_sk, :public_key]
    defstruct @enforce_keys

    defimpl Inspect do
      def inspect(_key, _opts), do: "#KilnCMS.Backups.Crypt.XWing.PrivateKey<redacted>"
    end
  end

  @typedoc "The expanded key pair of one identity (its fields are not public)."
  @type private_key :: %PrivateKey{
          seed: <<_::256>>,
          mlkem_dk: binary(),
          x25519_sk: binary(),
          public_key: binary()
        }

  @doc "Size of a public key (an age `age1pq` recipient's data): 1216 bytes."
  @spec public_key_size() :: pos_integer()
  def public_key_size, do: @public_key_size

  @doc "Size of `enc`, the stanza's second argument: 1120 bytes."
  @spec enc_size() :: pos_integer()
  def enc_size, do: @enc_size

  @doc "The HPKE info string the age stanza binds."
  @spec info() :: String.t()
  def info, do: @info

  @doc """
  Expands a 32-byte seed (an age PQ identity) into its key pair. The public
  key is `private.public_key`.
  """
  @spec derive(<<_::256>>) :: private_key()
  def derive(<<seed::binary-32>>) do
    <<d::binary-32, z::binary-32, x25519_seed::binary-32>> =
      :crypto.hash_xof(:shake256, seed, 96 * 8)

    {mlkem_ek, mlkem_dk} = MLKEM768.key_gen(d, z)
    {x25519_pk, x25519_sk} = :crypto.generate_key(:eddh, :x25519, x25519_seed)

    %PrivateKey{
      seed: seed,
      mlkem_dk: mlkem_dk,
      x25519_sk: x25519_sk,
      public_key: mlkem_ek <> x25519_pk
    }
  end

  @doc """
  Whether `public_key` is a well-formed MLKEM768-X25519 public key: 1216
  bytes whose ML-KEM part passes the FIPS 203 encapsulation key check.
  """
  @spec valid_public_key?(binary()) :: boolean()
  def valid_public_key?(<<mlkem_ek::binary-size(@mlkem_ek), _x25519::binary-32>>),
    do: MLKEM768.valid_encapsulation_key?(mlkem_ek)

  def valid_public_key?(_other), do: false

  @doc """
  HPKE SealBase of `plaintext` (the 16-byte file key) to `public_key`:
  `{enc, ciphertext}`.
  """
  @spec seal(binary(), binary()) :: {:ok, {binary(), binary()}} | {:error, atom()}
  def seal(<<mlkem_ek::binary-size(@mlkem_ek), x25519_pk::binary-32>>, plaintext) do
    {ss_mlkem, ct_mlkem} = :crypto.encapsulate_key(:mlkem768, mlkem_ek)
    {eph_pk, eph_sk} = :crypto.generate_key(:eddh, :x25519)

    case x25519(x25519_pk, eph_sk) do
      {:ok, ss_x25519} ->
        shared = combine(ss_mlkem, ss_x25519, eph_pk, x25519_pk)
        {key, nonce} = key_schedule(shared)

        {ct, tag} =
          :crypto.crypto_one_time_aead(:chacha20_poly1305, key, nonce, plaintext, "", true)

        {:ok, {ct_mlkem <> eph_pk, ct <> tag}}

      {:error, _low_order} ->
        {:error, :invalid_recipient}
    end
  rescue
    # Rescued, not re-raised: the NIF's stacktrace would carry the file key.
    _error -> {:error, :invalid_recipient}
  end

  def seal(_public_key, _plaintext), do: {:error, :invalid_recipient}

  @doc """
  HPKE OpenBase of `ciphertext` with `enc` and the private key.

  `{:error, :header}` for an `enc` that cannot be right (wrong size, or an
  X25519 part that gives the all-zero shared secret): the file is malformed.
  `{:error, :no_match}` when the AEAD refuses: the stanza is not for this key.
  """
  @spec open(private_key(), binary(), binary()) ::
          {:ok, binary()} | {:error, :header | :no_match}
  def open(%PrivateKey{} = key, enc, ciphertext) when byte_size(enc) == @enc_size do
    <<ct_mlkem::binary-size(@mlkem_ct), ct_x25519::binary-32>> = enc
    <<_mlkem_ek::binary-size(@mlkem_ek), x25519_pk::binary-32>> = key.public_key

    with {:ok, ss_mlkem} <- decapsulate(key.mlkem_dk, ct_mlkem),
         {:ok, ss_x25519} <- x25519(ct_x25519, key.x25519_sk) do
      shared = combine(ss_mlkem, ss_x25519, ct_x25519, x25519_pk)
      {aead_key, nonce} = key_schedule(shared)
      ct_size = byte_size(ciphertext) - 16
      <<ct::binary-size(^ct_size), tag::binary-16>> = ciphertext

      case :crypto.crypto_one_time_aead(:chacha20_poly1305, aead_key, nonce, ct, "", tag, false) do
        plaintext when is_binary(plaintext) -> {:ok, plaintext}
        :error -> {:error, :no_match}
      end
    else
      {:error, _reason} -> {:error, :header}
    end
  end

  def open(%PrivateKey{}, _enc, _ciphertext), do: {:error, :header}

  # A raise from the NIF would carry the decapsulation key in its stacktrace's
  # arguments (and from there reach a crash report), so it is rescued and
  # replaced, never re-raised. ML-KEM rejects implicitly: a well-sized but
  # wrong ciphertext gives a wrong secret, not an error, so a raise here means
  # the key itself is unusable.
  defp decapsulate(mlkem_dk, ct_mlkem) do
    {:ok, :crypto.decapsulate_key(:mlkem768, mlkem_dk, ct_mlkem)}
  rescue
    _error -> {:error, :decapsulation}
  end

  # X25519, refusing the all-zero result. OpenSSL refuses it itself (an
  # error); the explicit check covers a library that returns the zeros.
  defp x25519(peer_public, own_private) do
    case :crypto.compute_key(:eddh, peer_public, own_private, :x25519) do
      <<0::256>> -> {:error, :low_order}
      <<_::binary-32>> = shared -> {:ok, shared}
    end
  rescue
    ErlangError -> {:error, :low_order}
  end

  defp combine(ss_mlkem, ss_x25519, ct_x25519, pk_x25519) do
    :crypto.hash(:sha3_256, [ss_mlkem, ss_x25519, ct_x25519, pk_x25519, @label])
  end

  # RFC 9180 §5.1, mode_base: no PSK, the age info string, HKDF-SHA256.
  defp key_schedule(shared_secret) do
    psk_id_hash = labeled_extract("", "psk_id_hash", "")
    info_hash = labeled_extract("", "info_hash", @info)
    context = <<0>> <> psk_id_hash <> info_hash
    secret = labeled_extract(shared_secret, "secret", "")

    {labeled_expand(secret, "key", context, 32),
     labeled_expand(secret, "base_nonce", context, 12)}
  end

  defp labeled_extract(salt, label, ikm),
    do: KilnCMS.Backups.Crypt.HKDF.extract(salt, ["HPKE-v1", @suite_id, label, ikm])

  defp labeled_expand(prk, label, info, length) do
    KilnCMS.Backups.Crypt.HKDF.expand(
      prk,
      [<<length::16>>, "HPKE-v1", @suite_id, label, info],
      length
    )
  end
end
