defmodule KilnCMS.Backups.Crypt.Format do
  @moduledoc """
  The age v1 file format (#2224): the textual header and the STREAM payload
  of [age-encryption.org/v1][age], independent of the recipient type.

  `KilnCMS.Backups.Crypt` puts the `mlkem768x25519` stanza in it. This module
  takes the stanzas as data on the way out and an unwrap function on the way
  in, so the C2SP CCTV vectors for the header and the payload (most of which
  use X25519 identities) can run against it with a test-only unwrapper.

  ## Header

      age-encryption.org/v1
      -> mlkem768x25519 <enc, base64>
      <body, base64, wrapped at 64 columns, last line shorter than 64>
      --- <HMAC-SHA-256 of everything up to and including "---", base64>

  Base64 is standard, unpadded and must be canonical. Lines end in LF only.
  The MAC key is `HKDF-SHA-256(ikm = file key, salt = "", info = "header")`.

  ## Payload

  A 16-byte random nonce, then 64 KiB chunks, each ChaCha20-Poly1305 under
  `HKDF-SHA-256(ikm = file key, salt = nonce, info = "payload")` with the
  12-byte nonce `chunk counter (11 bytes, big endian) ‖ last-chunk flag`. The
  final chunk may be full but is empty only when the whole payload is.

  ## Bounded memory

  Both directions are lazy streams. The header is read up to
  1 MiB at most. Input elements are cut into pieces of at most 64 KiB first,
  so the payload holds about two chunks at a time whatever the caller's
  element size. Decryption emits a chunk only after its tag
  verified, and refuses a stream that ends without a valid final chunk or has
  anything after it.

  ## Errors

  Decryption raises `KilnCMS.Backups.Crypt.Error` with a `reason`, the four
  outcomes the age test kit distinguishes:

    * `:header`: the header is malformed (or a stanza for this key type is);
    * `:no_match`: no stanza unwraps with the key;
    * `:hmac`: a stanza unwrapped, but the header MAC is wrong;
    * `:payload`: the payload is truncated, tampered with or has trailing
      data. Chunks already emitted were authentic; the caller must still treat
      the whole output as failed (`KilnCMS.Backups.Crypt.decrypt_file/3`
      deletes it).

  [age]: https://c2sp.org/age
  """

  alias KilnCMS.Backups.Crypt.{Error, HKDF}

  @version_line "age-encryption.org/v1\n"
  @chunk 65_536
  @tag 16
  @sealed_chunk @chunk + @tag
  @max_header 1_048_576

  @typedoc "A recipient stanza: its arguments and its decoded body."
  @type stanza :: %{args: [String.t()], body: binary()}

  @typedoc """
  Given every stanza in the header, the file key, or `:no_match` when none is
  addressed to the key, or `:header` when one addressed to it is malformed.
  """
  @type unwrap :: ([stanza()] -> {:ok, <<_::128>>} | {:error, :no_match | :header})

  @doc "The plaintext size of one payload chunk: 64 KiB."
  @spec chunk_size() :: pos_integer()
  def chunk_size, do: @chunk

  @doc """
  Encrypts `plaintext` (any enumerable of binaries) under `file_key`, with
  `stanzas` (already wrapping that key) in the header. Lazy.
  """
  @spec encrypt(Enumerable.t(), <<_::128>>, [stanza()]) :: Enumerable.t()
  def encrypt(plaintext, <<file_key::binary-16>>, [_ | _] = stanzas) do
    nonce = :crypto.strong_rand_bytes(16)
    payload_key = HKDF.derive(file_key, nonce, "payload")
    header = encode_header(file_key, stanzas)

    Stream.transform(
      rechunk(plaintext),
      fn -> {<<>>, 0} end,
      fn data, {buffer, counter} ->
        encrypt_full_chunks(buffer <> IO.iodata_to_binary(data), counter, payload_key, [])
      end,
      fn {buffer, counter} ->
        {[seal_chunk(payload_key, counter, buffer, 1)], {<<>>, counter + 1}}
      end,
      fn _acc -> :ok end
    )
    |> then(&Stream.concat([[header, nonce], &1]))
  end

  # Emit every chunk that is followed by at least one more byte: only those
  # are certainly not the last. What is left (0..64 KiB) waits for more input
  # or for the end, where it becomes the final chunk.
  defp encrypt_full_chunks(<<chunk::binary-size(@chunk), rest::binary>>, counter, key, out)
       when byte_size(rest) > 0 do
    encrypt_full_chunks(rest, counter + 1, key, [seal_chunk(key, counter, chunk, 0) | out])
  end

  defp encrypt_full_chunks(buffer, counter, _key, out),
    do: {Enum.reverse(out), {buffer, counter}}

  # Input elements of any size become pieces of at most one chunk (sub-binaries
  # of the original, not copies), so one step never holds more than a chunk or
  # two of output, whatever the caller's element size.
  defp rechunk(enumerable) do
    Stream.flat_map(enumerable, fn data -> data |> IO.iodata_to_binary() |> pieces([]) end)
  end

  defp pieces(<<piece::binary-size(@chunk), rest::binary>>, acc) when rest != <<>>,
    do: pieces(rest, [piece | acc])

  defp pieces(last, acc), do: Enum.reverse([last | acc])

  defp seal_chunk(key, counter, plaintext, last) do
    {ct, tag} =
      :crypto.crypto_one_time_aead(
        :chacha20_poly1305,
        key,
        nonce(counter, last),
        plaintext,
        "",
        true
      )

    ct <> tag
  end

  defp nonce(counter, last) when counter < 0x10000000000000000000000,
    do: <<counter::88, last::8>>

  @doc "The header text for `stanzas`, MAC included."
  @spec encode_header(<<_::128>>, [stanza()]) :: binary()
  def encode_header(file_key, stanzas) do
    unsigned = IO.iodata_to_binary([@version_line, Enum.map(stanzas, &encode_stanza/1), "---"])
    unsigned <> " " <> b64(mac(file_key, unsigned)) <> "\n"
  end

  defp encode_stanza(%{args: [_ | _] = args, body: body}) do
    ["-> ", Enum.join(args, " "), "\n", wrap(b64(body))]
  end

  # Lines of 64; the last line must be shorter, so a body that fills its last
  # line (or is empty) ends with an empty one.
  defp wrap(text) do
    lines = for <<line::binary-size(64) <- text>>, do: [line, "\n"]
    tail_size = rem(byte_size(text), 64)
    [lines, binary_part(text, byte_size(text) - tail_size, tail_size), "\n"]
  end

  @doc """
  Decrypts `ciphertext` (any enumerable of binaries) with `unwrap`. Lazy:
  nothing is read until the result is consumed, and errors raise
  `KilnCMS.Backups.Crypt.Error` at the point they are found.
  """
  @spec decrypt(Enumerable.t(), unwrap()) :: Enumerable.t()
  def decrypt(ciphertext, unwrap) when is_function(unwrap, 1) do
    Stream.transform(
      rechunk(ciphertext),
      fn -> {:header, <<>>} end,
      fn data, state -> step(state, IO.iodata_to_binary(data), unwrap) end,
      &finish/1,
      fn _state -> :ok end
    )
  end

  defp step({:header, buffer}, data, unwrap) do
    buffer = buffer <> data

    case split_header(buffer) do
      {:ok, header, payload} ->
        key = open_header(header, unwrap)
        step({:nonce, key, <<>>}, payload, unwrap)

      :incomplete when byte_size(buffer) > @max_header ->
        raise Error, reason: :header

      :incomplete ->
        {[], {:header, buffer}}
    end
  end

  defp step({:nonce, file_key, buffer}, data, unwrap) do
    case buffer <> data do
      <<nonce::binary-16, rest::binary>> ->
        payload_key = HKDF.derive(file_key, nonce, "payload")
        step({:payload, payload_key, 0, <<>>}, rest, unwrap)

      short ->
        {[], {:nonce, file_key, short}}
    end
  end

  defp step({:failed}, _data, _unwrap), do: raise(Error, reason: :payload)

  defp step({:payload, key, counter, buffer}, data, _unwrap) do
    open_full_chunks(buffer <> data, key, counter, [])
  end

  # A sealed chunk followed by more bytes cannot be the final one. If it only
  # opens as a final chunk, it was one and the bytes after it are trailing
  # data: its (authentic) plaintext is released and then the stream fails, as
  # the reference implementation does, so the test kit's payload hashes match.
  defp open_full_chunks(<<sealed::binary-size(@sealed_chunk), rest::binary>>, key, counter, out)
       when byte_size(rest) > 0 do
    case open_chunk(key, counter, sealed, 0) do
      {:ok, plaintext} ->
        open_full_chunks(rest, key, counter + 1, [plaintext | out])

      :error ->
        case open_chunk(key, counter, sealed, 1) do
          {:ok, plaintext} -> {release_then_fail(Enum.reverse([plaintext | out])), {:failed}}
          :error -> raise Error, reason: :payload
        end
    end
  end

  defp open_full_chunks(buffer, key, counter, out),
    do: {Enum.reverse(out), {:payload, key, counter, buffer}}

  # End of input. The header and the nonce must be complete (a short or missing
  # nonce is a header failure, as the test kit classes it), and what is left
  # must be one valid final chunk: non-empty unless it is the only chunk.
  defp finish({:header, _buffer}), do: raise(Error, reason: :header)
  defp finish({:nonce, _key, _buffer}), do: raise(Error, reason: :header)

  defp finish({:failed}), do: raise(Error, reason: :payload)

  defp finish({:payload, key, counter, buffer}) when byte_size(buffer) >= @tag do
    case open_chunk(key, counter, buffer, 1) do
      {:ok, <<>>} when counter > 0 -> raise Error, reason: :payload
      {:ok, plaintext} -> {[plaintext], {:done}}
      :error -> finish_not_final(key, counter, buffer)
    end
  end

  defp finish({:payload, _key, _counter, _short}), do: raise(Error, reason: :payload)

  # A full chunk at the end that opens only as a non-final one: the stream was
  # cut after it. Released, then the stream fails (see `open_full_chunks/4`).
  defp finish_not_final(key, counter, buffer) when byte_size(buffer) == @sealed_chunk do
    case open_chunk(key, counter, buffer, 0) do
      {:ok, plaintext} -> {release_then_fail([plaintext]), {:failed}}
      :error -> raise Error, reason: :payload
    end
  end

  defp finish_not_final(_key, _counter, _buffer), do: raise(Error, reason: :payload)

  defp release_then_fail(plaintexts) do
    Stream.concat(plaintexts, Stream.map([:fail], fn :fail -> raise Error, reason: :payload end))
  end

  defp open_chunk(key, counter, sealed, last) do
    ct_size = byte_size(sealed) - @tag
    <<ct::binary-size(^ct_size), tag::binary-16>> = sealed

    case :crypto.crypto_one_time_aead(
           :chacha20_poly1305,
           key,
           nonce(counter, last),
           ct,
           "",
           tag,
           false
         ) do
      plaintext when is_binary(plaintext) -> {:ok, plaintext}
      :error -> :error
    end
  end

  @doc """
  The size of the header at the start of `prefix` (the first bytes of an
  age file), through the LF that ends its MAC line, or `:error` when
  `prefix` holds no complete header or the header is over 1 MiB. Checks
  nothing else: `decrypt/2` does.
  """
  @spec header_size(binary()) :: {:ok, pos_integer()} | :error
  def header_size(prefix) when is_binary(prefix) do
    case split_header(prefix) do
      {:ok, header, _payload} when byte_size(header) <= @max_header -> {:ok, byte_size(header)}
      _incomplete_or_too_long -> :error
    end
  end

  @doc """
  The plaintext size of a payload of `payload_size` bytes (the nonce and
  every sealed chunk), or `:error` when no valid payload has that size: one
  shorter than the nonce and a tag, a final chunk shorter than its tag, or an
  empty final chunk after a full one.
  """
  @spec plaintext_size(non_neg_integer()) :: {:ok, non_neg_integer()} | :error
  def plaintext_size(payload_size) when is_integer(payload_size) and payload_size >= 16 + @tag do
    sealed = payload_size - 16
    chunks = div(sealed + @sealed_chunk - 1, @sealed_chunk)
    last = sealed - (chunks - 1) * @sealed_chunk

    cond do
      last < @tag -> :error
      last == @tag and chunks > 1 -> :error
      true -> {:ok, sealed - chunks * @tag}
    end
  end

  def plaintext_size(_payload_size), do: :error

  # The header ends at the first line that starts with "---", which no stanza
  # line can (an argument line starts with "->", a body line is base64), and
  # runs through that line's LF.
  defp split_header(buffer) do
    with {mac_start, _} <- find_mac_line(buffer),
         {lf, 1} <- :binary.match(buffer, "\n", scope: {mac_start, byte_size(buffer) - mac_start}) do
      header_size = lf + 1
      <<header::binary-size(^header_size), payload::binary>> = buffer
      {:ok, header, payload}
    else
      _ -> :incomplete
    end
  end

  defp find_mac_line(buffer) do
    case :binary.match(buffer, "\n---") do
      {pos, _} -> {pos + 1, 3}
      :nomatch -> nil
    end
  end

  # Parse strictly, unwrap, then check the MAC.
  defp open_header(header, unwrap) do
    {stanzas, unsigned, mac} = parse_header(header)

    case unwrap.(stanzas) do
      {:ok, <<file_key::binary-16>>} ->
        if :crypto.hash_equals(mac(file_key, unsigned), mac),
          do: file_key,
          else: raise(Error, reason: :hmac)

      {:error, :no_match} ->
        raise Error, reason: :no_match

      _header_or_bad_key ->
        raise Error, reason: :header
    end
  end

  @doc false
  # The parsed header: stanzas, the bytes the MAC covers, and the MAC.
  @spec parse_header(binary()) :: {[stanza()], binary(), binary()}
  def parse_header(<<@version_line, rest::binary>> = header) do
    {stanzas, mac_line} = parse_stanzas(rest, [])
    unsigned_size = byte_size(header) - byte_size(mac_line) + 3

    with [_ | _] <- stanzas,
         <<"--- ", encoded::binary-43, "\n">> <- mac_line,
         {:ok, <<mac::binary-32>>} <- decode64(encoded) do
      {stanzas, binary_part(header, 0, unsigned_size), mac}
    else
      _ -> raise Error, reason: :header
    end
  end

  def parse_header(_other), do: raise(Error, reason: :header)

  defp parse_stanzas(<<"-> ", rest::binary>>, acc) do
    {line, rest} = take_line(rest)
    args = String.split(line, " ")

    if Enum.all?(args, &valid_argument?/1) do
      {body, rest} = parse_body(rest, [])
      parse_stanzas(rest, [%{args: args, body: body} | acc])
    else
      raise Error, reason: :header
    end
  end

  defp parse_stanzas(<<"---", _::binary>> = mac_line, acc), do: {Enum.reverse(acc), mac_line}
  defp parse_stanzas(_other, _acc), do: raise(Error, reason: :header)

  # Body lines: full lines of exactly 64 base64 characters, then one shorter
  # (possibly empty) final line. Decoded as a whole, canonically.
  defp parse_body(rest, lines) do
    {line, rest} = take_line(rest)

    cond do
      not base64_line?(line) ->
        raise Error, reason: :header

      byte_size(line) == 64 ->
        parse_body(rest, [line | lines])

      true ->
        case [line | lines] |> Enum.reverse() |> IO.iodata_to_binary() |> decode64() do
          {:ok, body} -> {body, rest}
          :error -> raise Error, reason: :header
        end
    end
  end

  defp take_line(binary) do
    case :binary.split(binary, "\n") do
      [line, rest] -> {line, rest}
      [_no_lf] -> raise Error, reason: :header
    end
  end

  defp valid_argument?(""), do: false
  defp valid_argument?(arg), do: arg |> :binary.bin_to_list() |> Enum.all?(&(&1 in 0x21..0x7E))

  defp base64_line?(line) do
    byte_size(line) <= 64 and
      line
      |> :binary.bin_to_list()
      |> Enum.all?(&(&1 in ?A..?Z or &1 in ?a..?z or &1 in ?0..?9 or &1 in [?+, ?/]))
  end

  @doc false
  # Standard base64 without padding, canonical only: re-encoding the result
  # must give back the input (no stray bits in the last character).
  @spec decode64(binary()) :: {:ok, binary()} | :error
  def decode64(encoded) do
    with false <- String.contains?(encoded, "="),
         {:ok, decoded} <- Base.decode64(encoded, padding: false),
         true <- b64(decoded) == encoded do
      {:ok, decoded}
    else
      _ -> :error
    end
  end

  @doc false
  @spec b64(binary()) :: binary()
  def b64(binary), do: Base.encode64(binary, padding: false)

  defp mac(file_key, unsigned) do
    :crypto.mac(:hmac, :sha256, HKDF.derive(file_key, "", "header"), unsigned)
  end
end
