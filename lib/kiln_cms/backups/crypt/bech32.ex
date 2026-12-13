defmodule KilnCMS.Backups.Crypt.Bech32 do
  @moduledoc """
  Bech32 as the age format uses it (#2224): [BIP 173][bip173], but with no
  length limit on the data part, so a 1216-byte post-quantum recipient fits.

  A string is all lowercase or all uppercase, never mixed, and the checksum is
  always computed over the lowercase form. age writes recipients in lowercase
  (`age1pq1…`) and identities in uppercase (`AGE-SECRET-KEY-PQ-1…`); both
  cases decode.

  [bip173]: https://github.com/bitcoin/bips/blob/master/bip-0173.mediawiki
  """

  import Bitwise

  @charset ~c"qpzry9x8gf2tvdw0s3jn54khce6mua7l"
  @generator [0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3]

  @char_to_value @charset |> Enum.with_index() |> Map.new()

  @doc """
  Encodes `data` under the human-readable part `hrp`, in lowercase.

  Use `String.upcase/1` on the result for an identity, as age does.
  """
  @spec encode(String.t(), binary()) :: String.t()
  def encode(hrp, data) when is_binary(hrp) and is_binary(data) do
    hrp = String.downcase(hrp)
    values = to_5bit(data)
    checksum = checksum(hrp, values)

    hrp <> "1" <> List.to_string(Enum.map(values ++ checksum, &Enum.at(@charset, &1)))
  end

  @doc """
  Decodes a Bech32 string into its lowercase human-readable part and its data.

  Refuses mixed case, characters outside the alphabet, a missing separator, a
  bad checksum and non-zero padding bits.
  """
  @spec decode(String.t()) :: {:ok, String.t(), binary()} | {:error, atom()}
  def decode(string) when is_binary(string) do
    lower = String.downcase(string)

    with :ok <- check_case(string, lower),
         :ok <- check_printable(string),
         {:ok, hrp, data_part} <- split(lower),
         {:ok, values} <- to_values(data_part),
         :ok <- verify_checksum(hrp, values),
         {:ok, data} <- from_5bit(Enum.drop(values, -6)) do
      {:ok, hrp, data}
    end
  end

  defp check_case(string, lower) do
    if string == lower or string == String.upcase(string), do: :ok, else: {:error, :mixed_case}
  end

  # On the input, not its lowercase: String.downcase/1 folds some non-ASCII
  # letters (U+212A KELVIN SIGN) to ASCII ones.
  defp check_printable(string) do
    if string |> :binary.bin_to_list() |> Enum.all?(&(&1 in 33..126)),
      do: :ok,
      else: {:error, :invalid_character}
  end

  defp split(lower) do
    case :binary.matches(lower, "1") do
      [] ->
        {:error, :no_separator}

      matches ->
        {pos, 1} = List.last(matches)
        hrp = binary_part(lower, 0, pos)
        data_part = binary_part(lower, pos + 1, byte_size(lower) - pos - 1)

        cond do
          hrp == "" -> {:error, :empty_hrp}
          byte_size(data_part) < 6 -> {:error, :too_short}
          true -> {:ok, hrp, data_part}
        end
    end
  end

  defp to_values(data_part) do
    data_part
    |> :binary.bin_to_list()
    |> Enum.reduce_while({:ok, []}, fn char, {:ok, acc} ->
      case Map.fetch(@char_to_value, char) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        :error -> {:halt, {:error, :invalid_character}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp verify_checksum(hrp, values) do
    if polymod(hrp_expand(hrp) ++ values) == 1, do: :ok, else: {:error, :bad_checksum}
  end

  defp checksum(hrp, values) do
    mod = bxor(polymod(hrp_expand(hrp) ++ values ++ [0, 0, 0, 0, 0, 0]), 1)
    for i <- 0..5, do: band(bsr(mod, 5 * (5 - i)), 31)
  end

  defp hrp_expand(hrp) do
    chars = :binary.bin_to_list(hrp)
    Enum.map(chars, &bsr(&1, 5)) ++ [0] ++ Enum.map(chars, &band(&1, 31))
  end

  defp polymod(values) do
    Enum.reduce(values, 1, fn value, chk ->
      top = bsr(chk, 25)
      chk = bxor(bsl(band(chk, 0x1FFFFFF), 5), value)

      @generator
      |> Enum.with_index()
      |> Enum.reduce(chk, &mix_generator(&1, &2, top))
    end)
  end

  defp mix_generator({g, i}, acc, top) do
    if band(bsr(top, i), 1) == 1, do: bxor(acc, g), else: acc
  end

  # 8-bit bytes to 5-bit groups, zero-padded at the end.
  defp to_5bit(data) do
    pad = rem(5 - rem(bit_size(data), 5), 5)
    for <<(group::5 <- <<data::bitstring, 0::size(pad)>>)>>, do: group
  end

  # 5-bit groups back to bytes. The leftover bits (fewer than 8) must be zero.
  defp from_5bit(values) do
    bits = for value <- values, into: <<>>, do: <<value::5>>
    whole = div(bit_size(bits), 8) * 8
    <<data::bitstring-size(^whole), rest::bitstring>> = bits
    pad = bit_size(rest)

    if bit_size(rest) < 5 and rest == <<0::size(pad)>>,
      do: {:ok, data},
      else: {:error, :bad_padding}
  end
end
