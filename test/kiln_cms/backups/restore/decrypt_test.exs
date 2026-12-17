defmodule KilnCMS.Backups.Restore.DecryptTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.Decrypt` (#3824): the full authentication pass,
  the plaintext stream and its length, and what each failure means.

  Most tests use `KilnCMS.Test.FakeAge`, so they run on a node without
  ML-KEM-768 (CI, #3851). The real round trips, with `KilnCMS.Backups.Crypt`
  and with the `age` binary, are skipped on such a node.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Crypt.Bech32
  alias KilnCMS.Backups.Restore.Decrypt
  alias KilnCMS.Test.FakeAge

  @moduletag :tmp_dir

  @without_ml_kem if(Crypt.available?(),
                    do: false,
                    else: "needs ML-KEM-768 in :crypto (OTP built against OpenSSL 3.5 or later)"
                  )

  defp identity_string,
    do: "age-secret-key-pq-" |> Bech32.encode(:crypto.strong_rand_bytes(32)) |> String.upcase()

  defp identity do
    {:ok, identity} = Crypt.parse_identity(identity_string())
    identity
  end

  defp write!(dir, data) do
    path = Path.join(dir, "kiln-db-20261118-031700.dump.age")
    File.write!(path, data)
    path
  end

  defp plaintext!(path, identity, decryptor) do
    {:ok, {length, stream}} = Decrypt.plaintext(path, identity, decryptor)
    data = Enum.join(stream)
    assert byte_size(data) == length
    data
  end

  describe "with the stand-in decryptor" do
    test "a whole file authenticates, and its plaintext has the length computed first", %{
      tmp_dir: dir
    } do
      identity = identity()

      for size <- [0, 1, 65_535, 65_536, 65_537, 200_000] do
        data = :crypto.strong_rand_bytes(size)
        path = write!(dir, FakeAge.encrypt(data, identity))

        assert Decrypt.authenticate(path, identity, FakeAge.decryptor()) == :ok
        assert plaintext!(path, identity, FakeAge.decryptor()) == data
      end
    end

    test "each failure is a reason, from the first chunk to the last", %{tmp_dir: dir} do
      identity = identity()
      data = :crypto.strong_rand_bytes(200_000)
      file = FakeAge.encrypt(data, identity)

      truncated = binary_part(file, 0, byte_size(file) - 20)
      # The last byte of the last chunk's tag: its final-chunk flag.
      not_final = binary_part(file, 0, byte_size(file) - 1) <> <<0>>
      trailing = file <> "more"

      for {damaged, reason} <- [
            {truncated, :payload},
            {not_final, :payload},
            {trailing, :payload},
            {"not an age file at all\n--- x\n" <> :binary.copy(<<0>>, 64), :header},
            {FakeAge.encrypt(data, identity()), :no_match}
          ] do
        path = write!(dir, damaged)
        assert Decrypt.authenticate(path, identity, FakeAge.decryptor()) == {:error, reason}
      end
    end

    test "a file that can't be read is unreadable, not a crash", %{tmp_dir: dir} do
      missing = Path.join(dir, "absent.dump.age")

      assert Decrypt.authenticate(missing, identity(), FakeAge.decryptor()) ==
               {:error, :unreadable}

      assert Decrypt.plaintext(missing, identity(), FakeAge.decryptor()) == {:error, :unreadable}
      assert Decrypt.authenticate(dir, identity(), FakeAge.decryptor()) == {:error, :unreadable}
    end

    test "a node without ML-KEM-768 says so", %{tmp_dir: dir} do
      identity = identity()
      path = write!(dir, FakeAge.encrypt("x", identity))
      decryptor = FakeAge.decryptor(unavailable: true)

      assert Decrypt.authenticate(path, identity, decryptor) == {:error, :unavailable}
      assert Decrypt.plaintext(path, identity, decryptor) == {:error, :unavailable}
    end

    test "plaintext/3 refuses a file whose sizes can't be an age file's", %{tmp_dir: dir} do
      identity = identity()
      file = FakeAge.encrypt(:crypto.strong_rand_bytes(70_000), identity)
      {:ok, header} = KilnCMS.Backups.Crypt.Format.header_size(file)

      assert Decrypt.plaintext(
               write!(dir, binary_part(file, 0, header + 20)),
               identity,
               fn ciphertext, _identity ->
                 ciphertext
               end
             ) ==
               {:error, :payload}

      assert Decrypt.plaintext(write!(dir, "no header"), identity, fn ciphertext, _identity ->
               ciphertext
             end) == {:error, :header}
    end

    test "nothing is decrypted until the stream is consumed", %{tmp_dir: dir} do
      identity = identity()
      path = write!(dir, FakeAge.encrypt("data", identity))
      test = self()

      decryptor = fn ciphertext, id ->
        send(test, :called)
        Stream.each(FakeAge.decryptor().(ciphertext, id), fn _ -> send(test, :chunk) end)
      end

      assert {:ok, {4, stream}} = Decrypt.plaintext(path, identity, decryptor)
      assert_received :called
      refute_received :chunk
      assert Enum.join(stream) == "data"
      assert_received :chunk
    end
  end

  describe "with the real age format and a known file key (no ML-KEM needed)" do
    alias KilnCMS.Backups.Crypt.Format

    # `Format` is what `Crypt.decrypt/2` runs once the ML-KEM stanza gave the
    # file key; here the key is simply known, so this runs on every node and
    # checks the layout arithmetic against the real decoder.
    setup do
      file_key = :crypto.strong_rand_bytes(16)

      decryptor = fn ciphertext, _identity ->
        Format.decrypt(ciphertext, fn _ -> {:ok, file_key} end)
      end

      %{file_key: file_key, decryptor: decryptor}
    end

    defp sealed(data, file_key, body \\ "") do
      [data] |> Format.encrypt(file_key, [%{args: ["kiln-test"], body: body}]) |> Enum.join()
    end

    test "every size across chunk boundaries authenticates and streams its exact length", ctx do
      identity = identity()

      for size <- [0, 1, 65_535, 65_536, 65_537, 131_072, 131_073, 300_000] do
        data = :crypto.strong_rand_bytes(size)
        path = write!(ctx.tmp_dir, sealed(data, ctx.file_key))

        assert Decrypt.authenticate(path, identity, ctx.decryptor) == :ok, "#{size} bytes"
        assert plaintext!(path, identity, ctx.decryptor) == data
      end
    end

    test "truncated, trailing data, or another key: damaged, never authenticated", ctx do
      identity = identity()
      file = sealed(:crypto.strong_rand_bytes(140_000), ctx.file_key)

      for {damaged, reason} <- [
            {binary_part(file, 0, byte_size(file) - 1), :payload},
            {binary_part(file, 0, byte_size(file) - 30_000), :payload},
            {file <> "trailing", :payload},
            {file <> :binary.copy(<<0>>, 65_552), :payload},
            {sealed("data", :crypto.strong_rand_bytes(16)), :hmac}
          ] do
        path = write!(ctx.tmp_dir, damaged)
        assert Decrypt.authenticate(path, identity, ctx.decryptor) == {:error, reason}
        assert Decrypt.classify(reason, identity, []) == :damaged
      end
    end

    test "a header just over 1 MiB that the decoder accepts is damaged, not changed later",
         ctx do
      identity = identity()

      # A stanza body big enough to put the header just past 1 MiB, where the
      # streaming decoder still finds it whole.
      body =
        Enum.find_value(Stream.iterate(770_000, &(&1 + 48)), fn n ->
          body = :binary.copy(<<1>>, n)

          size =
            byte_size(Format.encode_header(ctx.file_key, [%{args: ["kiln-test"], body: body}]))

          if size > 1_048_576 + 100, do: body
        end)

      path = write!(ctx.tmp_dir, sealed("data", ctx.file_key, body))

      # The decoder alone accepts it ...
      assert path |> File.read!() |> List.wrap() |> ctx.decryptor.(identity) |> Enum.join() ==
               "data"

      # ... but its layout isn't one the plaintext can be streamed from.
      assert Decrypt.authenticate(path, identity, ctx.decryptor) == {:error, :header}
      assert Decrypt.plaintext(path, identity, ctx.decryptor) == {:error, :header}
      assert Decrypt.classify(:header, identity, [Crypt.key_id(identity)]) == :damaged
    end
  end

  describe "classify/3" do
    test "no match: the header if this key was recorded, the wrong key if not, else either" do
      identity = identity()
      ours = Crypt.key_id(identity)
      other = Crypt.key_id(identity())

      assert Decrypt.classify(:no_match, identity, [other, ours]) == :header_damaged
      assert Decrypt.classify(:no_match, identity, [other]) == :wrong_key
      assert Decrypt.classify(:no_match, identity, []) == :wrong_key_or_damaged
    end

    test "a damaged file, an unreadable one, and a node that can't decrypt" do
      identity = identity()

      for reason <- [:header, :hmac, :payload],
          ids <- [[], [Crypt.key_id(identity)]],
          do: assert(Decrypt.classify(reason, identity, ids) == :damaged)

      assert Decrypt.classify(:unreadable, identity, []) == :unreadable
      assert Decrypt.classify(:unavailable, identity, []) == :no_ml_kem
    end
  end

  describe "with real age encryption" do
    @describetag skip: @without_ml_kem

    test "authenticates, streams the exact plaintext, and refuses a changed file", %{
      tmp_dir: dir
    } do
      identity = identity()
      data = :crypto.strong_rand_bytes(150_000)
      file = [data] |> Crypt.encrypt(Crypt.to_recipient(identity)) |> Enum.join()
      path = write!(dir, file)
      decryptor = Decrypt.default_decryptor()

      assert Decrypt.authenticate(path, identity, decryptor) == :ok
      assert plaintext!(path, identity, decryptor) == data

      assert Decrypt.authenticate(path, identity(), decryptor) == {:error, :no_match}

      head = binary_part(file, 0, byte_size(file) - 10)
      path = write!(dir, head)
      assert Decrypt.authenticate(path, identity, decryptor) == {:error, :payload}

      flipped = :binary.part(file, 0, 30) <> "X" <> :binary.part(file, 31, byte_size(file) - 31)
      path = write!(dir, flipped)
      assert {:error, reason} = Decrypt.authenticate(path, identity, decryptor)
      assert reason in [:header, :hmac, :no_match]
    end

    @age System.find_executable("age")
    @tag skip: is_nil(System.find_executable("age")) && "no age binary on PATH"
    test "reads what the age binary wrote, with a key file as age-keygen writes it", %{
      tmp_dir: dir
    } do
      key = identity_string()
      {:ok, identity} = Crypt.parse_identity(key)
      key_file = Path.join(dir, "key.txt")

      File.write!(
        key_file,
        "# created: now\n# public key: #{Crypt.to_recipient(identity)}\n#{key}\n"
      )

      data = :crypto.strong_rand_bytes(100_000)
      File.write!(Path.join(dir, "plain"), data)
      path = Path.join(dir, "kiln-db-20261118-031700.dump.age")

      assert {_, 0} =
               System.cmd(@age, [
                 "-r",
                 to_string(Crypt.to_recipient(identity)),
                 "-o",
                 path,
                 Path.join(dir, "plain")
               ])

      assert {:ok, read} = KilnCMS.Backups.Restore.Key.read_file(key_file)
      assert Decrypt.authenticate(path, read, Decrypt.default_decryptor()) == :ok
      assert plaintext!(path, read, Decrypt.default_decryptor()) == data
    end
  end
end
