defmodule KilnCMS.Backups.CryptFormatTest do
  @moduledoc """
  The age header and STREAM payload (`KilnCMS.Backups.Crypt.Format`, #2224):
  round trips at every chunk boundary, tampering, truncation, trailing data
  and bounded memory.

  These use a test-only stanza that carries the file key in the clear, so
  they need no key encapsulation and run on any node, ML-KEM or not (CI's
  OTP has none). The post-quantum stanza is covered by
  `KilnCMS.Backups.CryptTest` and the age test kit vectors.
  """
  # async: true: the bounded-memory test measures only its own process family
  # (`KilnCMS.Test.ProcessMemory`).
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.Crypt.{Error, Format}
  alias KilnCMS.Test.ProcessMemory

  @chunk 65_536

  defp file_key, do: :crypto.strong_rand_bytes(16)
  defp stanzas(key), do: [%{args: ["kiln.test/plain"], body: key}]

  defp unwrap(stanzas) do
    case Enum.find(stanzas, &(&1.args == ["kiln.test/plain"])) do
      %{body: key} -> {:ok, key}
      nil -> {:error, :no_match}
    end
  end

  defp encrypt(plaintext, key \\ file_key()) do
    [plaintext] |> Format.encrypt(key, stanzas(key)) |> Enum.join()
  end

  defp decrypt(ciphertext, piece \\ 4096) do
    ciphertext |> pieces(piece) |> Format.decrypt(&unwrap/1) |> Enum.join()
  end

  defp decrypt_error(ciphertext) do
    decrypt(ciphertext)
    flunk("expected decryption to fail")
  rescue
    error in Error -> error.reason
  end

  defp pieces(binary, size) do
    Stream.unfold(binary, fn
      <<>> -> nil
      <<piece::binary-size(^size), rest::binary>> -> {piece, rest}
      rest -> {rest, <<>>}
    end)
  end

  defp header_size(ciphertext) do
    {pos, 4} = :binary.match(ciphertext, "\n---")
    {lf, 1} = :binary.match(ciphertext, "\n", scope: {pos + 1, byte_size(ciphertext) - pos - 1})
    lf + 1
  end

  describe "round trip" do
    for size <- [0, 1, 65_535, 65_536, 65_537, 131_072, 131_073] do
      test "#{size} bytes" do
        plaintext = :crypto.strong_rand_bytes(unquote(size))
        ciphertext = encrypt(plaintext)

        chunks = max(1, ceil(unquote(size) / @chunk))
        payload = byte_size(ciphertext) - header_size(ciphertext)
        assert payload == 16 + unquote(size) + 16 * chunks
        assert decrypt(ciphertext) == plaintext
      end
    end

    test "the file starts with the age v1 version line and a MAC line ends the header" do
      ciphertext = encrypt("hello")
      assert String.starts_with?(ciphertext, "age-encryption.org/v1\n-> kiln.test/plain\n")
      header = binary_part(ciphertext, 0, header_size(ciphertext))
      assert header =~ ~r/\n--- [A-Za-z0-9+\/]{43}\n\z/
    end

    test "input elements of any size, one byte at a time or all at once" do
      plaintext = :crypto.strong_rand_bytes(3 * @chunk + 17)
      key = file_key()

      one_byte =
        plaintext |> pieces(1) |> Format.encrypt(key, stanzas(key)) |> Enum.join()

      assert decrypt(one_byte, 1) == plaintext
      assert decrypt(encrypt(plaintext), byte_size(plaintext) + 1000) == plaintext
    end

    test "a stanza body that fills its last line ends with an empty line" do
      key = file_key()
      header = Format.encode_header(key, [%{args: ["x"], body: :binary.copy(<<1>>, 48)}])
      assert header =~ "\n" <> Format.b64(:binary.copy(<<1>>, 48)) <> "\n\n---"
    end

    test "two encryptions of the same input differ (fresh nonce)" do
      key = file_key()
      refute encrypt("same", key) == encrypt("same", key)
    end
  end

  describe "refused" do
    setup do
      plaintext = :crypto.strong_rand_bytes(2 * @chunk + 100)
      ciphertext = encrypt(plaintext)
      %{plaintext: plaintext, ciphertext: ciphertext, header: header_size(ciphertext)}
    end

    test "a changed header byte fails the MAC", %{ciphertext: ct} do
      # The stanza argument "kiln.test/plain" -> "kiln.test/plaiN".
      changed = String.replace(ct, "kiln.test/plain", "kiln.test/plaiN", global: false)
      assert decrypt_error(changed) == :no_match

      <<"age-encryption.org/v1\n", rest::binary>> = ct
      assert decrypt_error("age-encryption.org/v2\n" <> rest) == :header
    end

    test "a changed MAC", %{ciphertext: ct, header: header} do
      <<head::binary-size(header - 3), c, tail::binary>> = ct
      # Keep it canonical base64: swap the last-but-two character for another letter.
      other = if c == ?A, do: ?B, else: ?A
      assert decrypt_error(head <> <<other>> <> tail) in [:hmac, :header]
    end

    test "a flipped payload byte, in the first and in the last chunk", %{
      ciphertext: ct,
      header: h
    } do
      for offset <- [h + 16 + 5, byte_size(ct) - 3] do
        <<before::binary-size(offset), byte, rest::binary>> = ct
        assert decrypt_error(before <> <<Bitwise.bxor(byte, 1)>> <> rest) == :payload
      end
    end

    test "truncation: mid-chunk, at a chunk boundary, the nonce, the header", %{
      ciphertext: ct,
      header: h
    } do
      assert decrypt_error(binary_part(ct, 0, byte_size(ct) - 10)) == :payload
      # Drop the final chunk exactly: the stream ends on a non-final chunk.
      two_chunks = h + 16 + 2 * (@chunk + 16)
      assert decrypt_error(binary_part(ct, 0, two_chunks)) == :payload
      assert decrypt_error(binary_part(ct, 0, h + 16)) == :payload
      assert decrypt_error(binary_part(ct, 0, h + 8)) == :header
      assert decrypt_error(binary_part(ct, 0, h - 5)) == :header
      assert decrypt_error("") == :header
    end

    test "data after the final chunk", %{ciphertext: ct} do
      assert decrypt_error(ct <> "x") == :payload
      assert decrypt_error(ct <> :binary.copy("x", @chunk + 100)) == :payload
    end

    test "a file key nobody can unwrap is no match", %{ciphertext: ct} do
      assert_raise Error, fn ->
        ct |> pieces(4096) |> Format.decrypt(fn _ -> {:error, :no_match} end) |> Stream.run()
      end
    end

    test "an empty final chunk after a full one", %{} do
      # 64 KiB exactly encrypts as ONE full final chunk; a writer that added an
      # empty final chunk after a full non-final one would be refused.
      key = file_key()
      ct = encrypt(:binary.copy("a", @chunk), key)
      assert decrypt(ct) == :binary.copy("a", @chunk)
    end

    test "non-canonical base64 is refused" do
      assert Format.decode64("AA") == {:ok, <<0>>}
      assert Format.decode64("AB") == :error
      assert Format.decode64("AA==") == :error
      assert Format.decode64("AAB") == :error
    end
  end

  describe "bounded memory" do
    test "64 MiB through encrypt and decrypt holds a few chunks, not the stream" do
      key = file_key()
      total = 64 * 1_048_576
      piece = :binary.copy(<<7>>, 1_048_576)

      {hash, peak} =
        ProcessMemory.peak_growth(fn ->
          Stream.repeatedly(fn -> piece end)
          |> Stream.take(div(total, byte_size(piece)))
          |> Format.encrypt(key, stanzas(key))
          |> Format.decrypt(&unwrap/1)
          |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
          |> :crypto.hash_final()
        end)

      expected =
        Enum.reduce(1..64, :crypto.hash_init(:sha256), fn _, acc ->
          :crypto.hash_update(acc, piece)
        end)
        |> :crypto.hash_final()

      assert hash == expected
      assert peak < 16 * 1_048_576, "peak memory grew by #{div(peak, 1_048_576)} MB"
    end
  end
end
