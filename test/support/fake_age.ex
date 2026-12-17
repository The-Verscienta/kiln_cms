defmodule KilnCMS.Test.FakeAge do
  @moduledoc """
  A reversible stand-in for age encryption (#3824), for the decrypt
  plumbing's tests on a node without ML-KEM-768 (CI, #3851).

  `encrypt/3` writes age's layout: a header that names one key id, a 16-byte
  nonce, then chunks of 64 KiB, each followed by a 16-byte "tag" whose last
  byte is the last-chunk flag. Nothing is secret: the plaintext is stored as
  it is. So `KilnCMS.Backups.Crypt.plaintext_size/2` and
  `KilnCMS.Backups.Crypt.Format.header_size/1` work on it unchanged.

  `decryptor/1` returns a decryptor for the `:decryptor` seams: lazy, a chunk
  at a time, raising `KilnCMS.Backups.Crypt.Error` as the real one does:
  `:no_match` when the header's key id isn't the identity's, `:header` for a
  malformed header, `:payload` for a bad tag, a missing final chunk or data
  after it. `unavailable: true` raises `:unavailable` at once, as on a node
  without ML-KEM-768.
  """

  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Crypt.Error

  @chunk 65_536
  @sealed @chunk + 16

  @doc "`plaintext` in the fake layout, for the key id of `identity` (or a key id string)."
  def encrypt(plaintext, identity_or_key_id) do
    key_id =
      if is_binary(identity_or_key_id),
        do: identity_or_key_id,
        else: Crypt.key_id(identity_or_key_id)

    header = "age-encryption.org/v1\n-> kiln-fake #{key_id}\n\n--- #{String.duplicate("A", 43)}\n"
    pieces = pieces(plaintext, [])
    last = length(pieces) - 1

    chunks =
      pieces
      |> Enum.with_index()
      |> Enum.map(fn {piece, i} -> piece <> tag(if(i == last, do: 1, else: 0)) end)

    IO.iodata_to_binary([header, <<0::128>>, chunks])
  end

  defp pieces(<<piece::binary-size(@chunk), rest::binary>>, acc) when rest != <<>>,
    do: pieces(rest, [piece | acc])

  defp pieces(last, acc), do: Enum.reverse([last | acc])

  defp tag(last), do: :binary.copy(<<0>>, 15) <> <<last>>

  @doc "A decryptor for the `:decryptor` seams. See the moduledoc."
  def decryptor(opts \\ []) do
    fn ciphertext, identity ->
      if opts[:unavailable], do: raise(Error, reason: :unavailable)
      key_id = Crypt.key_id(identity)

      Stream.transform(
        ciphertext,
        fn -> {:header, <<>>} end,
        fn data, state -> step(state, IO.iodata_to_binary(data), key_id) end,
        &finish/1,
        fn _state -> :ok end
      )
    end
  end

  defp step({:header, buffer}, data, key_id) do
    buffer = buffer <> data

    with {pos, _} <- :binary.match(buffer, "\n--- "),
         {lf, 1} <- :binary.match(buffer, "\n", scope: {pos + 1, byte_size(buffer) - pos - 1}) do
      <<header::binary-size(^lf + 1), rest::binary>> = buffer
      check_header(header, key_id)
      step({:nonce, <<>>}, rest, key_id)
    else
      _ -> {[], {:header, buffer}}
    end
  end

  defp step({:nonce, buffer}, data, key_id) do
    case buffer <> data do
      <<_nonce::binary-16, rest::binary>> -> step({:payload, <<>>}, rest, key_id)
      short -> {[], {:nonce, short}}
    end
  end

  defp step({:payload, buffer}, data, _key_id), do: open(buffer <> data, [])

  defp open(<<sealed::binary-size(@sealed), rest::binary>>, out) when rest != <<>> do
    case sealed do
      <<plain::binary-size(@chunk), 0::120, 0>> -> open(rest, [plain | out])
      _bad_tag -> raise Error, reason: :payload
    end
  end

  defp open(buffer, out), do: {Enum.reverse(out), {:payload, buffer}}

  defp finish({:payload, buffer}) when byte_size(buffer) >= 16 do
    size = byte_size(buffer) - 16

    case buffer do
      <<plain::binary-size(^size), 0::120, 1>> -> {[plain], {:done}}
      _not_final -> raise Error, reason: :payload
    end
  end

  defp finish({:payload, _short}), do: raise(Error, reason: :payload)
  defp finish(_header_or_nonce), do: raise(Error, reason: :header)

  defp check_header(header, key_id) do
    case String.split(header, "\n") do
      ["age-encryption.org/v1", "-> kiln-fake " <> ^key_id | _] -> :ok
      ["age-encryption.org/v1", "-> kiln-fake " <> _other | _] -> raise Error, reason: :no_match
      _malformed -> raise Error, reason: :header
    end
  end
end
