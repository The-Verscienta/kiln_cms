defmodule KilnCMS.Backups.Crypt.HKDF do
  @moduledoc """
  HKDF-SHA-256 ([RFC 5869][rfc5869]) on OTP's HMAC, for the age format
  (#2224): the header MAC key, the payload key and HPKE's key schedule.

  An empty salt is the same as 32 zero bytes, as RFC 5869 §2.2 says: HMAC
  pads its key with zeros to the block size either way.

  [rfc5869]: https://www.rfc-editor.org/rfc/rfc5869.html
  """

  @doc "HKDF-Extract: the pseudorandom key for `ikm` under `salt`."
  @spec extract(iodata(), iodata()) :: binary()
  def extract(salt, ikm), do: :crypto.mac(:hmac, :sha256, salt, ikm)

  @doc "HKDF-Expand: `length` bytes (at most 8160) from `prk` and `info`."
  @spec expand(binary(), iodata(), pos_integer()) :: binary()
  def expand(prk, info, length) when length in 1..8160 do
    info = IO.iodata_to_binary(info)

    {okm, _last} =
      Enum.reduce(1..ceil(length / 32), {<<>>, <<>>}, fn i, {acc, previous} ->
        block = :crypto.mac(:hmac, :sha256, prk, [previous, info, <<i>>])
        {acc <> block, block}
      end)

    binary_part(okm, 0, length)
  end

  @doc """
  age's `HKDF-SHA-256(ikm, salt, info)`: Extract, then 32 bytes of Expand.
  """
  @spec derive(binary(), binary(), binary()) :: <<_::256>>
  def derive(ikm, salt, info), do: salt |> extract(ikm) |> expand(info, 32)
end
