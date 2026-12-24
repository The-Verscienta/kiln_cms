defmodule KilnCMS.Backups.CryptTest do
  @moduledoc """
  `KilnCMS.Backups.Crypt` (#2224, ADR 0112): keys, key ids, round trips in
  recipient mode and key mode, refusals, files, and that no secret reaches an
  error.

  Parsing and key derivation use only hashes and X25519, so those tests run
  everywhere. Encrypting and decrypting need ML-KEM-768 in `:crypto` (OTP
  built against OpenSSL 3.5+); on a node without it those describes are
  skipped with that reason, and the refusal is tested instead.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Crypt.{Bech32, Error}

  @moduletag :tmp_dir

  @ml_kem? Crypt.available?()
  # `false` runs the test; a string skips it with that reason.
  @without_ml_kem if(@ml_kem?,
                    do: false,
                    else: "needs ML-KEM-768 in :crypto (OTP built against OpenSSL 3.5 or later)"
                  )

  # The example pair from the age specification (c2sp.org/age, "The
  # MLKEM768-X25519 (i.e. X-Wing) hybrid post-quantum recipient type").
  @spec_identity "AGE-SECRET-KEY-PQ-1XX76JRALNLXDMEW0CRK45QMCCH4X06SE84UN3VPM33W6HWDX0H3SK3ZQFR"
  @spec_recipient "../../support/fixtures/age_testkit/spec_example_recipient.txt"
                  |> Path.expand(__DIR__)
                  |> File.read!()
                  |> String.trim()

  defp new_identity_string do
    "age-secret-key-pq-" |> Bech32.encode(:crypto.strong_rand_bytes(32)) |> String.upcase()
  end

  defp new_identity do
    {:ok, identity} = Crypt.parse_identity(new_identity_string())
    identity
  end

  defp encrypt(data, recipients), do: [data] |> Crypt.encrypt(recipients) |> Enum.join()
  defp decrypt(data, identity), do: [data] |> Crypt.decrypt(identity) |> Enum.join()

  defp decrypt_error(data, identity) do
    decrypt(data, identity)
    flunk("expected decryption to fail")
  rescue
    error in Error -> error.reason
  end

  describe "identities and recipients" do
    test "the age spec's example identity derives the spec's example recipient" do
      {:ok, identity} = Crypt.parse_identity(@spec_identity)
      recipient = identity |> Crypt.to_recipient() |> to_string()

      assert recipient == @spec_recipient
      assert {:ok, parsed} = Crypt.parse_recipient(@spec_recipient)
      assert parsed == Crypt.to_recipient(identity)
      assert byte_size(parsed.public_key) == 1216
    end

    test "an identity parses in lowercase and from an age-keygen file" do
      key = new_identity_string()
      {:ok, a} = Crypt.parse_identity(key)
      {:ok, b} = Crypt.parse_identity(String.downcase(key))

      file = """
      # created: 2026-12-13T10:00:00Z
      # public key: #{Crypt.to_recipient(a)}
      #{key}
      """

      {:ok, c} = Crypt.parse_identity(file)
      assert Crypt.key_id(a) == Crypt.key_id(b)
      assert Crypt.key_id(a) == Crypt.key_id(c)
    end

    test "refusals name a reason, never the key" do
      key = new_identity_string()
      recipient = key |> Crypt.parse_identity() |> elem(1) |> Crypt.to_recipient() |> to_string()

      assert Crypt.parse_identity("") == {:error, :empty}
      assert Crypt.parse_identity("# only a comment\n") == {:error, :empty}
      assert Crypt.parse_identity(key <> "\n" <> new_identity_string()) == {:error, :not_one_key}
      assert Crypt.parse_identity(String.slice(key, 0..-2//1)) == {:error, :not_bech32}

      mixed = String.downcase(String.slice(key, 0..20)) <> String.slice(key, 21..-1//1)
      assert Crypt.parse_identity(mixed) == {:error, :not_bech32}

      # U+212A KELVIN SIGN lowercases to an ASCII "k": refused, as age does.
      kelvin = String.replace(key, "K", "\u212A", global: false)
      assert Crypt.parse_identity(kelvin) == {:error, :not_bech32}
      assert Crypt.parse_identity(recipient) == {:error, :wrong_type}

      # A classical age X25519 identity is a different type.
      x25519 =
        "age-secret-key-" |> Bech32.encode(:crypto.strong_rand_bytes(32)) |> String.upcase()

      assert Crypt.parse_identity(x25519) == {:error, :wrong_type}

      short = "age-secret-key-pq-" |> Bech32.encode(:crypto.strong_rand_bytes(31))
      assert Crypt.parse_identity(short) == {:error, :wrong_length}

      assert Crypt.parse_recipient(key) == {:error, :wrong_type}
      assert Crypt.parse_recipient("age1pq1qqqq") == {:error, :not_bech32}
    end

    test "a recipient whose ML-KEM key fails the FIPS 203 check is refused" do
      # All-ones bytes decode to coefficients of 4095, above q = 3329.
      bad = Bech32.encode("age1pq", :binary.copy(<<0xFF>>, 1216))
      assert Crypt.parse_recipient(bad) == {:error, :invalid_key}
    end

    test "several recipients: commas, spaces, lines, comments; duplicates once" do
      r1 = new_identity() |> Crypt.to_recipient() |> to_string()
      r2 = new_identity() |> Crypt.to_recipient() |> to_string()

      assert {:ok, [a, b]} = Crypt.parse_recipients("#{r1}, #{r2}")
      assert {to_string(a), to_string(b)} == {r1, r2}
      assert {:ok, [_, _]} = Crypt.parse_recipients("# backups\n#{r1}\n\n#{r2}\n#{r1}\n")
      assert Crypt.parse_recipients("") == {:error, :empty}
      assert Crypt.parse_recipients("#{r1}, nope") == {:error, :not_bech32}
    end

    test "inspect never shows the key" do
      key = new_identity_string()
      {:ok, identity} = Crypt.parse_identity(key)
      {:ok, "age-secret-key-pq-", seed} = Bech32.decode(key)

      shown = inspect(identity, limit: :infinity, structs: true)
      assert shown == "#KilnCMS.Backups.Crypt.Identity<redacted>"
      refute inspect(identity.key, limit: :infinity) =~ Base.encode16(seed)
    end
  end

  describe "key ids" do
    test "sha256: and 64 hex over the recipient string, the same for an identity" do
      identity = new_identity()
      recipient = Crypt.to_recipient(identity)
      id = Crypt.key_id(recipient)

      assert id ==
               "sha256:" <>
                 Base.encode16(:crypto.hash(:sha256, to_string(recipient)), case: :lower)

      assert Crypt.key_id(identity) == id
      assert Crypt.short_key_id(id) == binary_part(id, 7, 16)
      refute Crypt.key_id(new_identity()) == id
    end
  end

  describe "round trips" do
    @describetag skip: @without_ml_kem

    test "recipient mode: encrypted to the age1pq string alone, decrypted with the identity" do
      identity = new_identity()

      {:ok, recipient} =
        identity |> Crypt.to_recipient() |> to_string() |> Crypt.parse_recipient()

      plaintext = :crypto.strong_rand_bytes(200_000)

      ciphertext = encrypt(plaintext, recipient)
      assert String.starts_with?(ciphertext, "age-encryption.org/v1\n-> mlkem768x25519 ")
      assert decrypt(ciphertext, identity) == plaintext
    end

    test "key mode: the identity's own recipient" do
      identity = new_identity()
      plaintext = :crypto.strong_rand_bytes(65_537)
      assert plaintext |> encrypt(Crypt.to_recipient(identity)) |> decrypt(identity) == plaintext
    end

    test "several recipients: each identity decrypts alone" do
      a = new_identity()
      b = new_identity()
      ciphertext = encrypt("both", [Crypt.to_recipient(a), Crypt.to_recipient(b)])

      assert decrypt(ciphertext, a) == "both"
      assert decrypt(ciphertext, b) == "both"
    end

    test "the wrong key, tampering and truncation are refused" do
      identity = new_identity()
      ciphertext = encrypt(:crypto.strong_rand_bytes(70_000), Crypt.to_recipient(identity))

      assert decrypt_error(ciphertext, new_identity()) == :no_match

      assert decrypt_error(binary_part(ciphertext, 0, byte_size(ciphertext) - 1), identity) ==
               :payload

      <<before::binary-size(100), byte, rest::binary>> = ciphertext

      assert decrypt_error(before <> <<Bitwise.bxor(byte, 1)>> <> rest, identity) in [
               :header,
               :no_match
             ]
    end
  end

  describe "files" do
    @describetag skip: @without_ml_kem

    test "round trip, the outputs readable by their owner only", %{tmp_dir: dir} do
      identity = new_identity()
      plain = Path.join(dir, "db.dump")
      File.write!(plain, :crypto.strong_rand_bytes(300_000))

      assert :ok = Crypt.encrypt_file(plain, plain <> ".age", Crypt.to_recipient(identity))
      assert :ok = Crypt.decrypt_file(plain <> ".age", Path.join(dir, "back.dump"), identity)
      assert File.read!(Path.join(dir, "back.dump")) == File.read!(plain)
      assert Bitwise.band(File.stat!(plain <> ".age").mode, 0o777) == 0o600
    end

    test "a failed decryption leaves no output and no partial file", %{tmp_dir: dir} do
      identity = new_identity()
      source = Path.join(dir, "db.dump.age")

      File.write!(
        source,
        encrypt(:crypto.strong_rand_bytes(200_000), Crypt.to_recipient(identity))
      )

      File.write!(source, binary_part(File.read!(source), 0, 150_000))

      out = Path.join(dir, "db.dump")
      assert Crypt.decrypt_file(source, out, identity) == {:error, :payload}
      refute File.exists?(out)

      File.write!(out, "kept")
      assert Crypt.decrypt_file(source, out, new_identity()) == {:error, :no_match}
      assert File.read!(out) == "kept"
      assert File.ls!(dir) |> Enum.sort() == ["db.dump", "db.dump.age"]
    end
  end

  describe "no secret in an error" do
    @describetag skip: @without_ml_kem

    test "a corrupted decapsulation key fails without carrying it in a stacktrace" do
      identity = new_identity()
      ciphertext = encrypt("x", Crypt.to_recipient(identity))
      key = identity.key
      broken = %{identity | key: %{key | mlkem_dk: :binary.copy(<<0xAB>>, 2400)}}

      try do
        [ciphertext] |> Crypt.decrypt(broken) |> Stream.run()
        flunk("expected a failure")
      rescue
        error ->
          formatted = Exception.format(:error, error, __STACKTRACE__)
          refute formatted =~ "171, 171, 171"
          refute formatted =~ Base.encode16(key.seed)
          assert %Error{} = error
      end
    end
  end

  describe "plaintext_size/2 (#3824)" do
    alias KilnCMS.Backups.Crypt.Format

    # A header of 100 bytes, a nonce, then sealed chunks.
    defp size_for(plaintext) do
      chunks = max(div(plaintext + 65_535, 65_536), 1)
      100 + 16 + plaintext + 16 * chunks
    end

    test "is exact at every chunk boundary, from the layout alone" do
      for plaintext <- [0, 1, 65_535, 65_536, 65_537, 131_071, 131_072, 131_073, 10_000_000] do
        assert Crypt.plaintext_size(size_for(plaintext), 100) == {:ok, plaintext},
               "#{plaintext} bytes"
      end
    end

    test "refuses sizes no valid file has" do
      # No nonce, or no tag after it.
      for size <- [0, 99, 100, 115, 116, 131],
          do: assert(Crypt.plaintext_size(size, 100) == :error)

      # A final chunk shorter than its tag.
      assert Crypt.plaintext_size(100 + 16 + 65_552 + 1, 100) == :error
      assert Crypt.plaintext_size(100 + 16 + 65_552 + 15, 100) == :error
      # An empty final chunk after a full one.
      assert Crypt.plaintext_size(100 + 16 + 65_552 + 16, 100) == :error
      # A header bigger than the file, or none.
      assert Crypt.plaintext_size(50, 100) == :error
      assert Crypt.plaintext_size(500, 0) == :error
    end

    test "header_size/1 finds the header through its MAC line, and only a whole one" do
      header = "age-encryption.org/v1\n-> x y\nAAAA\n--- #{String.duplicate("A", 43)}\n"
      assert Format.header_size(header <> "payload") == {:ok, byte_size(header)}
      assert Format.header_size(header) == {:ok, byte_size(header)}
      assert Format.header_size(binary_part(header, 0, byte_size(header) - 1)) == :error
      assert Format.header_size("no header at all") == :error

      big = "age-encryption.org/v1\n" <> String.duplicate("A", 1_048_576) <> "\n--- x\n"
      assert Format.header_size(big) == :error
    end

    @tag skip: @without_ml_kem
    test "matches what a real file decrypts to" do
      identity = new_identity()

      for plaintext <- [0, 1, 65_536, 65_537, 200_000] do
        data = :crypto.strong_rand_bytes(plaintext)
        file = encrypt(data, Crypt.to_recipient(identity))
        {:ok, header} = Format.header_size(file)
        assert Crypt.plaintext_size(byte_size(file), header) == {:ok, plaintext}
        assert byte_size(decrypt(file, identity)) == plaintext
      end
    end
  end

  describe "generating keys (#3824)" do
    # Not gated on ML-KEM: generation uses Kiln's own ML-KEM key generation,
    # so it works, and is tested, on every node.

    test "a generated identity round-trips through its encoded form and its file" do
      {:ok, identity} = Crypt.generate_identity()
      recipient = Crypt.to_recipient(identity)
      key = Crypt.encode_identity(identity)

      assert key =~ ~r/\AAGE-SECRET-KEY-PQ-1[0-9A-Z]+\z/
      assert {:ok, parsed} = Crypt.parse_identity(key)
      assert Crypt.to_recipient(parsed) == recipient

      assert {:ok, from_file} = Crypt.parse_identity(Crypt.identity_file(identity))
      assert Crypt.to_recipient(from_file) == recipient
    end

    test "the identity file is age-keygen's layout, its public key line the recipient" do
      {:ok, identity} = Crypt.generate_identity()
      recipient = identity |> Crypt.to_recipient() |> to_string()

      assert [created, public_key, key, ""] =
               identity |> Crypt.identity_file() |> String.split("\n")

      assert "# created: " <> at = created
      assert {:ok, _at, 0} = DateTime.from_iso8601(at)
      assert public_key == "# public key: " <> recipient
      assert String.starts_with?(recipient, "age1pq1")
      assert {:ok, _} = Crypt.parse_recipient(recipient)
      assert key == Crypt.encode_identity(identity)
    end

    test "two calls give different keys" do
      {:ok, a} = Crypt.generate_identity()
      {:ok, b} = Crypt.generate_identity()

      assert Crypt.encode_identity(a) != Crypt.encode_identity(b)
      assert Crypt.key_id(a) != Crypt.key_id(b)
    end

    test "inspect never shows the generated key" do
      {:ok, identity} = Crypt.generate_identity()
      key = Crypt.encode_identity(identity)
      {:ok, "age-secret-key-pq-", seed} = Bech32.decode(key)

      shown = inspect(identity, limit: :infinity, printable_limit: :infinity)

      assert shown == "#KilnCMS.Backups.Crypt.Identity<redacted>"
      refute shown =~ key
      refute shown =~ String.downcase(key)
      refute shown =~ inspect(seed, limit: :infinity)
      assert inspect(identity.key) == "#KilnCMS.Backups.Crypt.XWing.PrivateKey<redacted>"
    end
  end

  describe "without ML-KEM" do
    @describetag skip: @ml_kem? && "this node has ML-KEM-768"

    test "encrypting and decrypting refuse, nothing falls back" do
      identity = new_identity()

      assert_raise Error, ~r/ML-KEM-768/, fn ->
        Crypt.encrypt(["x"], Crypt.to_recipient(identity))
      end

      assert_raise Error, ~r/ML-KEM-768/, fn -> Crypt.decrypt(["x"], identity) end
    end
  end

  describe "interop with the age binary" do
    @age System.find_executable("age") || "age"
    @describetag skip:
                   @without_ml_kem ||
                     (is_nil(System.find_executable("age")) &&
                        "no age binary (1.3 or later) on PATH")

    test "age decrypts what Kiln wrote, and Kiln decrypts what age wrote", %{tmp_dir: dir} do
      key = new_identity_string()
      {:ok, identity} = Crypt.parse_identity(key)
      recipient = identity |> Crypt.to_recipient() |> to_string()
      key_file = Path.join(dir, "key.txt")
      File.write!(key_file, key <> "\n")
      plaintext = :crypto.strong_rand_bytes(150_000)
      File.write!(Path.join(dir, "plain"), plaintext)

      :ok =
        Crypt.encrypt_file(
          Path.join(dir, "plain"),
          Path.join(dir, "kiln.age"),
          Crypt.to_recipient(identity)
        )

      assert {_, 0} =
               System.cmd(@age, [
                 "-d",
                 "-i",
                 key_file,
                 "-o",
                 Path.join(dir, "out1"),
                 Path.join(dir, "kiln.age")
               ])

      assert File.read!(Path.join(dir, "out1")) == plaintext

      assert {_, 0} =
               System.cmd(@age, [
                 "-r",
                 recipient,
                 "-o",
                 Path.join(dir, "age.age"),
                 Path.join(dir, "plain")
               ])

      assert :ok = Crypt.decrypt_file(Path.join(dir, "age.age"), Path.join(dir, "out2"), identity)
      assert File.read!(Path.join(dir, "out2")) == plaintext
    end

    test "age decrypts with a generated identity file (#3824)", %{tmp_dir: dir} do
      {:ok, identity} = Crypt.generate_identity()
      key_file = Path.join(dir, "generated.key")
      File.write!(key_file, Crypt.identity_file(identity))
      plaintext = :crypto.strong_rand_bytes(100_000)
      ciphertext = encrypt(plaintext, Crypt.to_recipient(identity))
      File.write!(Path.join(dir, "kiln.age"), ciphertext)

      assert {_, 0} =
               System.cmd(@age, [
                 "-d",
                 "-i",
                 key_file,
                 "-o",
                 Path.join(dir, "out"),
                 Path.join(dir, "kiln.age")
               ])

      assert File.read!(Path.join(dir, "out")) == plaintext
    end
  end
end
