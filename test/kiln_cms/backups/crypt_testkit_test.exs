defmodule KilnCMS.Backups.CryptTestkitTest do
  @moduledoc """
  The C2SP CCTV age test kit (#2224, ADR 0112) against
  `KilnCMS.Backups.Crypt`: proof that Kiln reads age files the way the
  reference implementation does, byte for byte.

  Each vector in `test/support/fixtures/age_testkit` names an outcome
  (`success`, `no match`, `HMAC failure`, `header failure`, `payload
  failure`), the identities to try, and the SHA-256 of every byte of
  plaintext an implementation may release, even when decryption fails later.

  The `hybrid_*` vectors use the post-quantum identity Kiln uses, through
  `KilnCMS.Backups.Crypt` itself. The rest test the header and the payload
  with X25519 identities, which Kiln does not support; a test-only X25519
  unwrapper (below, from the age spec's "X25519 recipient stanza") stands in
  for one so the format checks still run against Kiln's parser.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Crypt.{Bech32, Error, Format, HKDF}

  @dir Path.expand("../../support/fixtures/age_testkit", __DIR__)
  @vectors @dir |> File.ls!() |> Enum.reject(&String.contains?(&1, ".")) |> Enum.sort()

  @outcomes %{
    "success" => :ok,
    "no match" => :no_match,
    "HMAC failure" => :hmac,
    "header failure" => :header,
    "payload failure" => :payload
  }

  test "the fixtures are all here" do
    assert length(@vectors) == 85
    assert Enum.count(@vectors, &String.starts_with?(&1, "hybrid")) == 18
  end

  # The post-quantum vectors need ML-KEM-768 in `:crypto`; on a node without
  # it (an OTP built against OpenSSL older than 3.5) they are skipped, saying
  # so, and the format vectors still run.
  @ml_kem? Crypt.available?()

  for name <- @vectors do
    if String.starts_with?(name, "hybrid") and not @ml_kem? do
      @tag skip: "needs ML-KEM-768 in :crypto (OTP built against OpenSSL 3.5 or later)"
    end

    test "vector #{name}" do
      vector = read_vector(unquote(name))
      {released, outcome} = run(vector)

      assert outcome == vector.expect,
             "#{unquote(name)} (#{vector.comment}): expected #{inspect(vector.expect)}, " <>
               "got #{inspect(outcome)}"

      # A vector with no `payload` releases nothing.
      assert sha256(released) == (vector.payload || sha256("")),
             "#{unquote(name)}: the plaintext released before the outcome does not match"
    end
  end

  defp run(vector) do
    unwrap = combined_unwrap(vector.identities)

    # Feed the file in uneven pieces, so no chunk boundary lines up with an
    # input boundary by accident.
    input = pieces(vector.file, 7919)

    try do
      input |> Format.decrypt(unwrap) |> Enum.each(&send(self(), {:released, &1}))
      {drain([]), :ok}
    rescue
      error in Error -> {drain([]), error.reason}
    end
  end

  defp drain(acc) do
    receive do
      {:released, chunk} -> drain([acc, chunk])
    after
      0 -> IO.iodata_to_binary(acc)
    end
  end

  defp pieces(binary, size) do
    Stream.unfold(binary, fn
      <<>> -> nil
      <<piece::binary-size(^size), rest::binary>> -> {piece, rest}
      rest -> {rest, <<>>}
    end)
  end

  # As age does with several identities: each in turn; a malformed stanza
  # addressed to one stops everything.
  defp combined_unwrap(identities) do
    fn stanzas ->
      Enum.reduce_while(identities, {:error, :no_match}, &try_identity(&1, &2, stanzas))
    end
  end

  defp try_identity(identity, no_match, stanzas) do
    case unwrap(identity, stanzas) do
      {:ok, _file_key} = found -> {:halt, found}
      {:error, :no_match} -> {:cont, no_match}
      {:error, :header} = header -> {:halt, header}
    end
  end

  defp unwrap({:pq, identity}, stanzas), do: Crypt.unwrap_with(identity).(stanzas)
  defp unwrap({:x25519, secret}, stanzas), do: x25519_unwrap(secret, stanzas)

  # The X25519 recipient stanza, identity side, from the age spec. Test-only.
  defp x25519_unwrap(secret, stanzas) do
    {public, _} = :crypto.generate_key(:eddh, :x25519, secret)

    Enum.reduce_while(stanzas, {:error, :no_match}, fn
      %{args: ["X25519" | args], body: body}, no_match ->
        case x25519_open(secret, public, args, body) do
          {:ok, key} -> {:halt, {:ok, key}}
          :no_match -> {:cont, no_match}
          :header -> {:halt, {:error, :header}}
        end

      _other, no_match ->
        {:cont, no_match}
    end)
  end

  defp x25519_open(secret, public, [encoded_share], <<body::binary-32>>) do
    with {:ok, <<share::binary-32>>} <- Format.decode64(encoded_share),
         {:ok, shared} <- x25519(share, secret) do
      wrap_key = HKDF.derive(shared, share <> public, "age-encryption.org/v1/X25519")
      <<ct::binary-16, tag::binary-16>> = body

      case :crypto.crypto_one_time_aead(
             :chacha20_poly1305,
             wrap_key,
             <<0::96>>,
             ct,
             "",
             tag,
             false
           ) do
        :error -> :no_match
        file_key -> {:ok, file_key}
      end
    else
      _ -> :header
    end
  end

  defp x25519_open(_secret, _public, _args, _body), do: :header

  defp x25519(share, secret) do
    case :crypto.compute_key(:eddh, share, secret, :x25519) do
      <<0::256>> -> :error
      shared -> {:ok, shared}
    end
  rescue
    ErlangError -> :error
  end

  defp read_vector(name) do
    [head, file] = @dir |> Path.join(name) |> File.read!() |> :binary.split("\n\n")

    fields =
      head
      |> String.split("\n")
      |> Enum.map(fn line -> line |> String.split(": ", parts: 2) |> List.to_tuple() end)

    file = if {"compressed", "zlib"} in fields, do: :zlib.uncompress(file), else: file

    %{
      expect: Map.fetch!(@outcomes, value(fields, "expect")),
      payload: value(fields, "payload"),
      comment: value(fields, "comment") || "",
      identities: for({"identity", key} <- fields, do: identity(key)),
      file: file
    }
  end

  defp value(fields, key) do
    Enum.find_value(fields, fn
      {^key, value} -> value
      _other -> nil
    end)
  end

  defp identity("AGE-SECRET-KEY-PQ-" <> _ = key) do
    {:ok, identity} = Crypt.parse_identity(key)
    {:pq, identity}
  end

  defp identity("AGE-SECRET-KEY-" <> _ = key) do
    {:ok, "age-secret-key-", secret} = Bech32.decode(key)
    {:x25519, secret}
  end

  defp sha256(data), do: :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower)
end
