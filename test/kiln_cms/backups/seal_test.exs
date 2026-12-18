defmodule KilnCMS.Backups.SealTest do
  @moduledoc """
  `KilnCMS.Backups.Seal` (#3824): the run's recorded decision, the plaintext
  partial created private, and sealing a verified file to its `.age` name.

  The cipher is `KilnCMS.Test.Sealer`: a reversible fake on any node, and the
  real one where `:crypto` has ML-KEM-768 (those tests skip with the reason
  elsewhere). `async: false`: the cipher and the encryption configuration
  are VM-wide.
  """
  use ExUnit.Case, async: false

  alias KilnCMS.Backups.{Artifact, Checksum, Crypt, Seal}
  alias KilnCMS.Backups.Crypt.Config, as: CryptConfig
  alias KilnCMS.Test.{BackupKeys, FakeAge, Sealer}

  @moduletag :tmp_dir

  @without_ml_kem if(Crypt.available?(),
                    do: false,
                    else: "needs ML-KEM-768 in :crypto (OTP built against OpenSSL 3.5 or later)"
                  )

  setup do
    on_exit(fn -> Sealer.use(:real) end)
    key = BackupKeys.new_key()
    other = BackupKeys.recipient_of(BackupKeys.new_key())

    previous =
      BackupKeys.configure(%{
        "BACKUP_ENCRYPTION_KEY" => key,
        "BACKUP_ENCRYPTION_RECIPIENT" => other
      })

    on_exit(fn -> BackupKeys.restore(previous) end)
    %{key: key, other: other}
  end

  defp decision! do
    Sealer.use(:fake)
    {:ok, decision} = CryptConfig.decision()
    decision
  end

  defp plain!(dir, name, bytes) do
    final = Path.join(dir, name)
    partial = Artifact.partial_name(final, "12-1")
    :ok = Seal.create_private(partial)
    File.write!(partial, bytes)
    {partial, final}
  end

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  describe "the recorded decision" do
    test "round-trips through state.json as public keys and sorted key ids", %{
      key: key,
      other: other
    } do
      decision = decision!()
      state = Seal.to_state(decision)

      assert state["key_ids"] ==
               Enum.sort([BackupKeys.key_id_of(key), BackupKeys.key_id_of(other)])

      assert state["recipients"] == [BackupKeys.recipient_of(key), other]
      refute inspect(state) =~ key
      assert {:ok, ^decision} = state |> Jason.encode!() |> Jason.decode!() |> Seal.from_state()

      assert Seal.to_state(nil) == nil
      assert {:ok, nil} = Seal.from_state(nil)
    end

    test "a record that isn't what to_state wrote is unreadable, never plaintext", %{other: other} do
      state = Seal.to_state(decision!())

      for bad <- [
            %{state | "key_ids" => Enum.reverse(state["key_ids"])},
            %{state | "key_ids" => tl(state["key_ids"])},
            %{state | "recipients" => ["age1pq1notakey"]},
            %{state | "recipients" => []},
            %{state | "recipients" => List.duplicate(other, 17)},
            Map.delete(state, "key_ids"),
            "on",
            %{}
          ] do
        assert {:error, :unreadable} = Seal.from_state(bad), inspect(bad)
      end
    end

    test "same?/2 compares the keys, and on against off", %{other: other} do
      decision = decision!()
      assert Seal.same?(nil, nil)
      assert Seal.same?(decision, decision)
      refute Seal.same?(decision, nil)
      refute Seal.same?(nil, decision)

      previous = BackupKeys.configure(%{"BACKUP_ENCRYPTION_RECIPIENT" => other})
      {:ok, fewer} = CryptConfig.decision()
      BackupKeys.restore(previous)
      refute Seal.same?(decision, fewer)
    end
  end

  test "create_private/1 makes an empty file only its owner can read, replacing a stale one", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "kiln-db-20261217-101500.dump.7-1.partial")
    File.write!(path, "stale")
    File.chmod!(path, 0o644)

    assert :ok = Seal.create_private(path)
    assert File.read!(path) == ""
    assert mode(path) == 0o600
  end

  describe "seal/4 (fake cipher)" do
    test "writes the .age partial 0600, hashed over the ciphertext, and removes the plaintext",
         %{tmp_dir: dir, key: key} do
      decision = decision!()
      bytes = :crypto.strong_rand_bytes(200_000)
      {partial, final} = plain!(dir, "kiln-db-20261217-101500.dump", bytes)

      assert {:ok, sealed} = Seal.seal(partial, final, "12-1", decision)

      assert sealed.final == final <> ".age"
      assert sealed.partial == Path.join(dir, "kiln-db-20261217-101500.dump.age.12-1.partial")

      assert {:ok, %{encrypted?: true, partial?: true}} =
               Artifact.parse_file(Path.basename(sealed.partial))

      assert sealed.key_ids == decision.key_ids
      refute File.exists?(partial)
      assert mode(sealed.partial) == 0o600

      assert {:ok, sha256, size} = Checksum.file(sealed.partial)
      assert {sealed.sha256, sealed.bytes} == {sha256, size}
      refute sha256 == Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

      # The fake cipher writes to the first recipient: the key's own.
      {:ok, identity} = Crypt.parse_identity(key)

      plaintext =
        sealed.partial |> File.stream!(65_536) |> FakeAge.decryptor().(identity) |> Enum.join()

      assert plaintext == bytes
    end

    test "an untagged partial is the .age name's own .partial (pre-migrate, backup.sh)", %{
      tmp_dir: dir
    } do
      decision = decision!()
      final = Path.join(dir, "kiln-db-20261217-101500.dump")
      partial = Artifact.partial_name(final, nil)
      :ok = Seal.create_private(partial)
      File.write!(partial, "dump")

      assert {:ok, %{partial: sealed}} = Seal.seal(partial, final, nil, decision)
      assert sealed == final <> ".age.partial"
    end

    for {mode, why} <- [
          unavailable: :unavailable,
          fail: :invalid_recipient,
          truncate: :size_mismatch
        ] do
      test "#{mode}: an error naming the file, and neither partial left", %{tmp_dir: dir} do
        decision = decision!()
        Sealer.use(unquote(mode))
        {partial, final} = plain!(dir, "kiln-media-20261217-101500.part02.tar.gz", "tar bytes")

        assert {:error,
                {:seal, "kiln-media-20261217-101500.part02.tar.gz", unquote(why)} = reason} =
                 Seal.seal(partial, final, "12-1", decision)

        assert File.ls!(dir) == []

        assert Seal.describe(reason) =~
                 "Could not encrypt kiln-media-20261217-101500.part02.tar.gz"

        assert Seal.describe(reason) =~ "not kept in plaintext"
      end
    end
  end

  describe "seal/4 (real cipher)" do
    @describetag skip: @without_ml_kem

    test "decrypts with the key, and with the other recipient's key, to the same bytes", %{
      tmp_dir: dir,
      key: key
    } do
      Sealer.use(:real)
      {:ok, decision} = CryptConfig.decision()
      bytes = :crypto.strong_rand_bytes(3 * 65_536 + 17)
      {partial, final} = plain!(dir, "kiln-db-20261217-101500.dump", bytes)

      assert {:ok, sealed} = Seal.seal(partial, final, "12-1", decision)
      {:ok, identity} = Crypt.parse_identity(key)

      assert sealed.partial |> File.stream!(65_536) |> Crypt.decrypt(identity) |> Enum.join() ==
               bytes
    end
  end
end
