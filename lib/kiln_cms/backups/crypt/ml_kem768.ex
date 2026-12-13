defmodule KilnCMS.Backups.Crypt.MLKEM768 do
  @moduledoc """
  The one piece of ML-KEM-768 that OTP's `:crypto` does not offer (#2224):
  deriving a key pair from its 64-byte seed, `ML-KEM.KeyGen_internal(d, z)`
  of [FIPS 203][fips203] (Algorithms 13 and 16).

  ## Why it is here

  An age post-quantum identity is a 32-byte seed. SHAKE256 expands it to the
  ML-KEM seed `d ‖ z` and an X25519 key (`KilnCMS.Backups.Crypt.XWing`).
  `:crypto.generate_key(:mlkem768, [], key)` imports only the 2400-byte
  *expanded* decapsulation key (OpenSSL's `EVP_PKEY_new_raw_private_key`) and
  refuses the seed, so the expansion has to happen before OTP sees the key.
  Encapsulation and decapsulation themselves stay in OTP
  (`:crypto.encapsulate_key/2`, `:crypto.decapsulate_key/3`).

  ## What it is not

  Not constant-time: it runs on the BEAM with ordinary integers. It runs once
  per identity, on the operator's own key, never on input an attacker
  chooses, and its only timing exposure is local to the node holding the key
  (ADR 0112). It is checked against the C2SP CCTV age vectors (a wrong key
  pair cannot decrypt them) and OpenSSL re-checks `H(ek)` inside the expanded
  key when it imports it.

  [fips203]: https://nvlpubs.nist.gov/nistpubs/FIPS/NIST.FIPS.203.pdf
  """

  import Bitwise

  @q 3329
  @k 3
  @eta1 2

  @encapsulation_key_size 384 * @k + 32
  @decapsulation_key_size 768 * @k + 96

  bit_rev7 = fn i ->
    for b <- 0..6, reduce: 0 do
      acc -> bor(acc, bsl(band(bsr(i, b), 1), 6 - b))
    end
  end

  pow_mod = fn base, exp ->
    Enum.reduce(1..exp//1, 1, fn _, acc -> rem(acc * base, 3329) end)
  end

  @zetas 0..127 |> Enum.map(&pow_mod.(17, bit_rev7.(&1))) |> List.to_tuple()
  @gammas 0..127 |> Enum.map(&pow_mod.(17, 2 * bit_rev7.(&1) + 1)) |> List.to_tuple()

  @doc "Size of an ML-KEM-768 encapsulation (public) key in bytes: 1184."
  @spec encapsulation_key_size() :: pos_integer()
  def encapsulation_key_size, do: @encapsulation_key_size

  @doc "Size of an expanded ML-KEM-768 decapsulation key in bytes: 2400."
  @spec decapsulation_key_size() :: pos_integer()
  def decapsulation_key_size, do: @decapsulation_key_size

  @doc """
  `ML-KEM.KeyGen_internal(d, z)`: the encapsulation key and the expanded
  decapsulation key (`dk_PKE ‖ ek ‖ H(ek) ‖ z`) for a 32-byte `d` and `z`.
  """
  @spec key_gen(<<_::256>>, <<_::256>>) :: {binary(), binary()}
  def key_gen(<<d::binary-32>>, <<z::binary-32>>) do
    {ek_pke, dk_pke} = pke_key_gen(d)
    ek = ek_pke
    {ek, dk_pke <> ek <> :crypto.hash(:sha3_256, ek) <> z}
  end

  @doc """
  The encapsulation key check of FIPS 203 §7.2: the right length, and every
  12-bit coefficient below q (so it re-encodes to itself).
  """
  @spec valid_encapsulation_key?(binary()) :: boolean()
  def valid_encapsulation_key?(<<t::binary-size(384 * @k), _rho::binary-32>>) do
    t |> byte_decode12() |> Enum.all?(&(&1 < @q))
  end

  def valid_encapsulation_key?(_other), do: false

  # K-PKE.KeyGen(d), Algorithm 13.
  defp pke_key_gen(d) do
    <<rho::binary-32, sigma::binary-32>> = :crypto.hash(:sha3_512, d <> <<@k>>)

    a_hat =
      for i <- 0..(@k - 1) do
        for j <- 0..(@k - 1), do: sample_ntt(rho <> <<j, i>>)
      end

    s = for n <- 0..(@k - 1), do: sample_cbd(prf(sigma, n))
    e = for n <- @k..(2 * @k - 1), do: sample_cbd(prf(sigma, n))

    s_hat = Enum.map(s, &ntt/1)
    e_hat = Enum.map(e, &ntt/1)

    t_hat =
      a_hat
      |> Enum.zip(e_hat)
      |> Enum.map(fn {row, e_i} ->
        row
        |> Enum.zip(s_hat)
        |> Enum.map(fn {a_ij, s_j} -> multiply_ntts(a_ij, s_j) end)
        |> Enum.reduce(e_i, &add/2)
      end)

    ek_pke = Enum.map_join(t_hat, &byte_encode12/1) <> rho
    dk_pke = Enum.map_join(s_hat, &byte_encode12/1)
    {ek_pke, dk_pke}
  end

  # PRF_η(s, b) = SHAKE256(s ‖ b, 64·η bytes).
  defp prf(sigma, n), do: :crypto.hash_xof(:shake256, sigma <> <<n>>, 8 * 64 * @eta1)

  # SampleNTT, Algorithm 7: rejection sampling from SHAKE128. 3 bytes give two
  # 12-bit candidates; one below q is kept. 168 bytes is one SHAKE128 block,
  # and asking for more output re-derives a longer prefix of the same stream.
  defp sample_ntt(seed), do: sample_ntt(seed, 168 * 5)

  defp sample_ntt(seed, length) do
    stream = :crypto.hash_xof(:shake128, seed, 8 * length)

    case take_coefficients(stream, [], 0) do
      {:ok, coefficients} -> coefficients
      :more -> sample_ntt(seed, length + 168)
    end
  end

  defp take_coefficients(_stream, acc, 256), do: {:ok, Enum.reverse(acc)}

  defp take_coefficients(<<c0, c1, c2, rest::binary>>, acc, count) do
    d1 = c0 + 256 * band(c1, 15)
    d2 = bsr(c1, 4) + 16 * c2

    {acc, count} = if d1 < @q, do: {[d1 | acc], count + 1}, else: {acc, count}

    {acc, count} =
      if d2 < @q and count < 256, do: {[d2 | acc], count + 1}, else: {acc, count}

    take_coefficients(rest, acc, count)
  end

  defp take_coefficients(_short, _acc, _count), do: :more

  # SamplePolyCBD_η, Algorithm 8, for η = 2: each coefficient is (b0 + b1) −
  # (b2 + b3) over four consecutive bits, taken least significant bit first
  # within each byte.
  defp sample_cbd(bytes) do
    for <<byte <- bytes>>, nibble <- [band(byte, 15), bsr(byte, 4)] do
      x = band(nibble, 1) + band(bsr(nibble, 1), 1)
      y = band(bsr(nibble, 2), 1) + band(bsr(nibble, 3), 1)
      Integer.mod(x - y, @q)
    end
  end

  # NTT, Algorithm 9, one layer at a time: a layer of length `len` splits the
  # polynomial into blocks of 2·len, and block b uses zeta number 128/len + b.
  defp ntt(f), do: ntt_layers(f, 128)

  defp ntt_layers(f, len) when len < 2, do: f

  defp ntt_layers(f, len) do
    f
    |> Enum.chunk_every(2 * len)
    |> Enum.with_index()
    |> Enum.flat_map(fn {block, b} ->
      zeta = elem(@zetas, div(128, len) + b)
      {low, high} = Enum.split(block, len)

      products = Enum.map(high, &rem(zeta * &1, @q))
      new_low = Enum.zip_with(low, products, &rem(&1 + &2, @q))
      new_high = Enum.zip_with(low, products, &Integer.mod(&1 - &2, @q))
      new_low ++ new_high
    end)
    |> ntt_layers(div(len, 2))
  end

  # MultiplyNTTs, Algorithm 11, with BaseCaseMultiply (Algorithm 12).
  defp multiply_ntts(f, g) do
    f
    |> Enum.chunk_every(2)
    |> Enum.zip(Enum.chunk_every(g, 2))
    |> Enum.with_index()
    |> Enum.flat_map(fn {{[a0, a1], [b0, b1]}, i} ->
      gamma = elem(@gammas, i)
      [rem(a0 * b0 + rem(a1 * b1, @q) * gamma, @q), rem(a0 * b1 + a1 * b0, @q)]
    end)
  end

  defp add(f, g), do: Enum.zip_with(f, g, &rem(&1 + &2, @q))

  # ByteEncode_12, Algorithm 5: each coefficient as 12 bits, least significant
  # bit first, so two coefficients fill three bytes.
  defp byte_encode12(f) do
    for [a, b] <- Enum.chunk_every(f, 2), into: <<>> do
      <<band(a, 0xFF), bor(bsr(a, 8), bsl(band(b, 15), 4)), bsr(b, 4)>>
    end
  end

  defp byte_decode12(bytes) do
    for <<b0, b1, b2 <- bytes>>,
        c <- [bor(b0, bsl(band(b1, 15), 8)), bor(bsr(b1, 4), bsl(b2, 4))],
        do: c
  end
end
