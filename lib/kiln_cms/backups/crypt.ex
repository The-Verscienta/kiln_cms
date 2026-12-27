defmodule KilnCMS.Backups.Crypt do
  @moduledoc """
  At-rest encryption for backup artifacts in the age format (#2224, #3824,
  ADR 0112), with age's post-quantum hybrid recipient type,
  `mlkem768x25519`.

  A file this module encrypts is a standard age v1 file: `age -d -i key.txt`
  (age 1.3 or later) decrypts it without Kiln, and this module decrypts what
  `age -r age1pq1…` wrote.

  **Producers** encrypt each backup file through `KilnCMS.Backups.Seal`,
  which streams the checked plaintext through `encrypt/2` into the file's
  `.age` partial (#3824): the in-app dump and media parts
  (`KilnCMS.Backups.Steps`, `KilnCMS.Backups.MediaArchive`) and the
  pre-migrate dump (`KilnCMS.Backups.Before.Migrate`). `encrypt_file/3` is
  not used by them. **Readers:** `bin/backup verify` and
  `bin/backup preflight` decrypt an encrypted backup as a stream, into a
  command's standard input and never to disk
  (`KilnCMS.Backups.Restore.Decrypt`). `decrypt_file/3` is not used by them.

  ## Keys

    * An **identity** (`AGE-SECRET-KEY-PQ-1…`, `age-keygen -pq`) can decrypt.
      It is 32 random bytes; the public key is derived from it.
    * A **recipient** (`age1pq1…`, `age-keygen -y`) can only encrypt. It is
      the 1216-byte public key: ML-KEM-768 plus X25519.
    * A **key id** is a short fingerprint of a recipient (`key_id/1`), for a
      manifest to say which key a backup needs without holding the key.

  `generate_identity/0` makes a new identity; `encode_identity/1` and
  `identity_file/1` give the forms `age-keygen -pq` writes.

  Losing the identity loses every backup encrypted to it. Nothing here can
  recover one.

  ## Streams and files

  `encrypt/2` and `decrypt/2` turn an enumerable of binaries into a lazy
  stream, in bounded memory (one 64 KiB chunk plus one input element). Errors
  raise `KilnCMS.Backups.Crypt.Error` when the stream is consumed.
  `encrypt_file/3` and `decrypt_file/3` write through a temporary file in the
  destination's directory and rename it only on success, so a failed
  decryption never leaves partial plaintext behind.

  ## Fail closed

  Encrypting and decrypting check that `:crypto` offers ML-KEM-768
  (`KilnCMS.Crypto.Capabilities`) and refuse with `:unavailable` when it
  does not. Parsing and generating keys do not need it. There is no
  fallback to a classical recipient.
  """

  alias KilnCMS.Backups.Crypt.{Bech32, Error, Format, XWing}
  alias KilnCMS.Crypto.Capabilities

  @identity_hrp "age-secret-key-pq-"
  @recipient_hrp "age1pq"
  @stanza_type "mlkem768x25519"

  defmodule Recipient do
    @moduledoc """
    An age post-quantum recipient: the public key a backup is encrypted to.
    `to_string/1` gives its `age1pq1…` form.
    """
    @enforce_keys [:public_key]
    defstruct @enforce_keys

    @type t :: %__MODULE__{public_key: binary()}

    defimpl String.Chars do
      def to_string(%{public_key: public_key}),
        do: KilnCMS.Backups.Crypt.Bech32.encode("age1pq", public_key)
    end
  end

  defmodule Identity do
    @moduledoc """
    An age post-quantum identity: the secret that decrypts. Its `inspect/2`
    output never shows the key, so it cannot reach a log or a crash report
    through one.
    """
    @enforce_keys [:key]
    defstruct @enforce_keys

    @type t :: %__MODULE__{key: struct()}

    defimpl Inspect do
      def inspect(_identity, _opts), do: "#KilnCMS.Backups.Crypt.Identity<redacted>"
    end
  end

  @typedoc "Why a key string was refused. Never carries the string."
  @type parse_error ::
          :empty | :not_one_key | :not_bech32 | :wrong_type | :wrong_length | :invalid_key

  @doc """
  Whether this node can encrypt and decrypt: its `:crypto` offers
  ML-KEM-768.
  """
  @spec available?() :: boolean()
  def available?, do: Capabilities.ml_kem?(Capabilities.report())

  @doc """
  Parses an age post-quantum identity, `AGE-SECRET-KEY-PQ-1…`.

  Takes the key alone or an identity file as `age-keygen` writes it: lines
  starting with `#` and blank lines are skipped, and exactly one key must
  remain.
  """
  @spec parse_identity(String.t()) :: {:ok, Identity.t()} | {:error, parse_error()}
  def parse_identity(text) when is_binary(text) do
    with {:ok, line} <- one_key(text),
         {:ok, @identity_hrp, seed} <- decode(line),
         :ok <- size(seed, 32),
         {:ok, key} <- derive(seed) do
      {:ok, %Identity{key: key}}
    else
      {:ok, _other_hrp, _data} -> {:error, :wrong_type}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Parses an age post-quantum recipient, `age1pq1…`.

  Takes the recipient alone or a recipients file with exactly one recipient
  (lines starting with `#` and blank lines are skipped). Refuses a public key
  whose ML-KEM part fails the FIPS 203 encapsulation key check.
  """
  @spec parse_recipient(String.t()) :: {:ok, Recipient.t()} | {:error, parse_error()}
  def parse_recipient(text) when is_binary(text) do
    with {:ok, line} <- one_key(text),
         {:ok, @recipient_hrp, public_key} <- decode(line),
         :ok <- size(public_key, XWing.public_key_size()),
         true <- XWing.valid_public_key?(public_key) || {:error, :invalid_key} do
      {:ok, %Recipient{public_key: public_key}}
    else
      {:ok, _other_hrp, _data} -> {:error, :wrong_type}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Generates a new age post-quantum identity from 32 random bytes, as
  `age-keygen -pq` does.

  Works on a node without ML-KEM-768 in `:crypto`: deriving the key pair
  uses only Kiln's own ML-KEM key generation, hashes and X25519. Where
  ML-KEM is available the new pair is also proven with a seal and an open,
  as `parse_identity/1` does. `{:error, :invalid_key}` only when that proof
  fails, which a working `:crypto` never does.

  The identity is shown to an operator once (`identity_file/1`) and never
  stored by Kiln.
  """
  @spec generate_identity() :: {:ok, Identity.t()} | {:error, :invalid_key}
  def generate_identity do
    with {:ok, key} <- derive(:crypto.strong_rand_bytes(32)) do
      {:ok, %Identity{key: key}}
    end
  end

  @doc """
  The `AGE-SECRET-KEY-PQ-1…` form of an identity: bech32, upper case, as
  `age-keygen -pq` writes it. `parse_identity/1` reads it back.

  The result is the secret itself: never log it or put it in an error.
  """
  @spec encode_identity(Identity.t()) :: String.t()
  def encode_identity(%Identity{key: key}),
    do: @identity_hrp |> Bech32.encode(key.seed) |> String.upcase()

  @doc """
  The text of an identity file as `age-keygen` writes it: a `# created:`
  line (UTC, to the second), a `# public key: age1pq1…` line, then the key,
  ending in a newline. `parse_identity/1`, `age -d -i` and `restore.sh`
  read it.

  Holds the secret, like `encode_identity/1`.
  """
  @spec identity_file(Identity.t()) :: String.t()
  def identity_file(%Identity{} = identity) do
    created = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    """
    # created: #{created}
    # public key: #{to_recipient(identity)}
    #{encode_identity(identity)}
    """
  end

  # Expands the seed and, where ML-KEM is available, proves the key pair works
  # with a seal and an open, so a key OpenSSL would refuse fails here, at
  # parse, rather than at the first restore. A raise from `:crypto` would carry
  # the key in its stacktrace's arguments, so it is rescued and replaced, never
  # re-raised.
  defp derive(seed) do
    key = XWing.derive(seed)
    if available?(), do: self_test(key), else: {:ok, key}
  rescue
    _error -> {:error, :invalid_key}
  end

  defp self_test(key) do
    probe = :crypto.strong_rand_bytes(16)

    with {:ok, {enc, body}} <- XWing.seal(key.public_key, probe),
         {:ok, ^probe} <- XWing.open(key, enc, body) do
      {:ok, key}
    else
      _ -> {:error, :invalid_key}
    end
  end

  @doc """
  Parses one or more age post-quantum recipients, separated by commas,
  whitespace or lines (a recipients file: `#` lines are comments).
  Duplicates count once. Refuses an empty list and any entry that
  `parse_recipient/1` refuses.
  """
  @spec parse_recipients(String.t()) :: {:ok, [Recipient.t(), ...]} | {:error, parse_error()}
  def parse_recipients(text) when is_binary(text) do
    entries =
      text
      |> String.split(["\r\n", "\n"])
      |> Enum.reject(&String.starts_with?(String.trim(&1), "#"))
      |> Enum.flat_map(&String.split(&1, [",", " ", "\t"], trim: true))

    entries
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case parse_recipient(entry) do
        {:ok, recipient} -> {:cont, {:ok, [recipient | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, []} -> {:error, :empty}
      {:ok, recipients} -> {:ok, recipients |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp one_key(text) do
    lines =
      text
      |> String.split(["\r\n", "\n"])
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

    case lines do
      [] -> {:error, :empty}
      [line] -> {:ok, line}
      _many -> {:error, :not_one_key}
    end
  end

  defp decode(line) do
    case Bech32.decode(line) do
      {:ok, hrp, data} -> {:ok, hrp, data}
      {:error, _reason} -> {:error, :not_bech32}
    end
  end

  defp size(data, expected) when byte_size(data) == expected, do: :ok
  defp size(_data, _expected), do: {:error, :wrong_length}

  @doc "The recipient an identity decrypts for."
  @spec to_recipient(Identity.t()) :: Recipient.t()
  def to_recipient(%Identity{key: key}), do: %Recipient{public_key: key.public_key}

  @doc """
  The key id of a recipient: `"sha256:"` and the SHA-256, in lowercase hex,
  of its canonical `age1pq1…` string (lowercase, no surrounding space).

  Names the key a backup needs; it is not a secret and cannot be turned back
  into the key. Hashing the string rather than the raw public key lets a shell
  script compute the same id: `printf %s "$recipient" | sha256sum`. The same
  `sha256:` form as Kiln's provenance key ids. `short_key_id/1` is the
  display form.
  """
  @spec key_id(Recipient.t() | Identity.t()) :: String.t()
  def key_id(%Identity{} = identity), do: identity |> to_recipient() |> key_id()

  def key_id(%Recipient{} = recipient) do
    "sha256:" <> Base.encode16(:crypto.hash(:sha256, to_string(recipient)), case: :lower)
  end

  @doc "The first 16 hex characters of a key id, for display."
  @spec short_key_id(String.t()) :: String.t()
  def short_key_id("sha256:" <> <<short::binary-16, _rest::binary>>), do: short
  def short_key_id(other) when is_binary(other), do: other

  @doc """
  Encrypts `plaintext` (an enumerable of binaries) to one recipient or
  several (one stanza each; any one of their identities decrypts). Lazy; see
  the moduledoc. Raises `KilnCMS.Backups.Crypt.Error` (`:unavailable`) at
  once on a node without ML-KEM-768.
  """
  @spec encrypt(Enumerable.t(), Recipient.t() | [Recipient.t(), ...]) :: Enumerable.t()
  def encrypt(plaintext, %Recipient{} = recipient), do: encrypt(plaintext, [recipient])

  def encrypt(plaintext, [%Recipient{} | _] = recipients) do
    ensure_available!()
    file_key = :crypto.strong_rand_bytes(16)

    stanzas =
      for %Recipient{public_key: public_key} <- recipients do
        case XWing.seal(public_key, file_key) do
          {:ok, {enc, body}} -> %{args: [@stanza_type, Format.b64(enc)], body: body}
          {:error, :invalid_recipient} -> raise Error, reason: :invalid_recipient
        end
      end

    Format.encrypt(plaintext, file_key, stanzas)
  end

  @doc """
  Decrypts `ciphertext` (an enumerable of binaries) with `identity`. Lazy;
  errors raise `KilnCMS.Backups.Crypt.Error` as the stream is consumed. A
  chunk is emitted only once it authenticated, but a stream that later fails
  must be treated as failed as a whole.
  """
  @spec decrypt(Enumerable.t(), Identity.t()) :: Enumerable.t()
  def decrypt(ciphertext, %Identity{key: key}) do
    ensure_available!()
    Format.decrypt(ciphertext, &unwrap(&1, key))
  end

  @doc """
  The plaintext size of an age file of `file_size` bytes whose header is
  `header_size` bytes (`KilnCMS.Backups.Crypt.Format.header_size/1`), from
  the payload's layout alone: a 16-byte nonce, then chunks of 64 KiB, each
  sealed with a 16-byte tag, the last one shorter. `:error` when no valid
  file has those sizes.

  Exact for an authentic file, so a reader can stop a command's input at it
  without waiting for the end of the stream. It proves nothing about the
  file: `decrypt/2` does.
  """
  @spec plaintext_size(non_neg_integer(), pos_integer()) :: {:ok, non_neg_integer()} | :error
  def plaintext_size(file_size, header_size)
      when is_integer(file_size) and is_integer(header_size) and header_size > 0 and
             file_size >= header_size,
      do: Format.plaintext_size(file_size - header_size)

  def plaintext_size(_file_size, _header_size), do: :error

  @doc false
  # The identity's unwrap function for `KilnCMS.Backups.Crypt.Format`, for the
  # age test kit runner, which combines it with other identities.
  @spec unwrap_with(Identity.t()) :: Format.unwrap()
  def unwrap_with(%Identity{key: key}), do: &unwrap(&1, key)

  @doc """
  Encrypts the file at `source` to `destination`. The destination appears
  only once the whole file is written, readable by its owner only.
  """
  @spec encrypt_file(Path.t(), Path.t(), Recipient.t() | [Recipient.t(), ...]) ::
          :ok | {:error, Error.reason() | term()}
  def encrypt_file(source, destination, recipients) do
    write_through(destination, fn -> source |> read_stream() |> encrypt(recipients) end)
  end

  @doc """
  Decrypts the file at `source` to `destination`. On any failure the
  destination is not created (or left as it was) and no partial plaintext
  remains.
  """
  @spec decrypt_file(Path.t(), Path.t(), Identity.t()) :: :ok | {:error, Error.reason() | term()}
  def decrypt_file(source, destination, %Identity{} = identity) do
    write_through(destination, fn -> source |> read_stream() |> decrypt(identity) end)
  end

  # `path` comes from the caller (a backup producer or restore task), never
  # from request input.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_stream(path), do: File.stream!(path, Format.chunk_size() + 16)

  # Writes into a temporary file beside the destination and renames it into
  # place only after every byte is written and synced. The file sits in a
  # directory made private (0700) before the file exists, so no other local
  # user can open it while plaintext is written. Any failure raised in this
  # process removes the directory: no partial plaintext stays behind. (A
  # killed process or a crashed node can still leave it; see ADR 0112.)
  defp write_through(destination, stream_fun) do
    dir =
      Path.join(
        Path.dirname(destination),
        ".#{Path.basename(destination)}.#{Base.url_encode64(:crypto.strong_rand_bytes(6))}.partial"
      )

    with :ok <- make_private_dir(dir) do
      temp = Path.join(dir, "data")
      result = write_temp(temp, stream_fun)
      finish_write(result, dir, temp, destination)
    end
  end

  # `dir` is built here beside the caller's destination, never from request
  # input.
  # sobelow_skip ["Traversal.FileModule"]
  defp make_private_dir(dir) do
    with :ok <- File.mkdir(dir) do
      case :file.change_mode(dir, 0o700) do
        :ok ->
          :ok

        {:error, _reason} = error ->
          File.rmdir(dir)
          error
      end
    end
  end

  defp write_temp(temp, stream_fun) do
    case :file.open(temp, [:write, :binary, :exclusive, :raw]) do
      {:ok, io} ->
        try do
          :ok = :file.change_mode(temp, 0o600)
          stream_fun.() |> Enum.each(&write!(io, &1))
          :ok = :file.sync(io)
        rescue
          error in Error -> {:error, error.reason}
          error in File.Error -> {:error, error.reason}
          _other -> {:error, :write_failed}
        catch
          _kind, _value -> {:error, :write_failed}
        after
          :file.close(io)
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp write!(io, data) do
    case :file.write(io, data) do
      :ok -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "write", path: "backup file"
    end
  end

  # `dir` and `temp` are built here beside the caller's destination, never
  # from request input.
  # sobelow_skip ["Traversal.FileModule"]
  defp finish_write(result, dir, temp, destination) do
    result = with :ok <- result, do: File.rename(temp, destination)
    File.rm_rf(dir)
    result
  end

  defp ensure_available! do
    if not available?(), do: raise(Error, reason: :unavailable)
  end

  # The identity side of the stanza (age spec, "mlkem768x25519 recipient
  # stanza"): ignore every other type; for ours, exactly two arguments, the
  # second a canonical base64 encoding of 1120 bytes, and a body of exactly 32
  # bytes, checked before decrypting. The first stanza that opens wins; a
  # malformed one of our type fails the header.
  defp unwrap(stanzas, key) do
    Enum.reduce_while(stanzas, {:error, :no_match}, fn
      %{args: [@stanza_type | args], body: body}, no_match ->
        case open_stanza(args, body, key) do
          {:ok, file_key} -> {:halt, {:ok, file_key}}
          {:error, :no_match} -> {:cont, no_match}
          {:error, :header} -> {:halt, {:error, :header}}
        end

      _other_type, no_match ->
        {:cont, no_match}
    end)
  end

  defp open_stanza([encoded_enc], <<body::binary-32>>, key) do
    with {:ok, enc} <- Format.decode64(encoded_enc),
         true <- byte_size(enc) == XWing.enc_size() do
      case XWing.open(key, enc, body) do
        {:ok, <<file_key::binary-16>>} -> {:ok, file_key}
        {:ok, _wrong_size} -> {:error, :header}
        {:error, reason} -> {:error, reason}
      end
    else
      _ -> {:error, :header}
    end
  end

  defp open_stanza(_args, _body, _key), do: {:error, :header}
end
