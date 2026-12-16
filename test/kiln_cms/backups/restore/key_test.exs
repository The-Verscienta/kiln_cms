defmodule KilnCMS.Backups.Restore.KeyTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.Key` (#3824): where `verify` and `preflight` get
  the key to decrypt with, and that a key file's text never leaves
  `read_file/1`: not in what it returns, not in a log.

  Parsing needs no ML-KEM-768, so this runs everywhere.

  `async: false`: key mode is the VM-wide `KilnCMS.Backups.Crypt` env.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Crypt.{Bech32, Identity}
  alias KilnCMS.Backups.Restore.Key

  @moduletag :tmp_dir

  defp key_string,
    do: "age-secret-key-pq-" |> Bech32.encode(:crypto.strong_rand_bytes(32)) |> String.upcase()

  defp file!(dir, name, text) do
    path = Path.join(dir, name)
    File.write!(path, text)
    path
  end

  describe "read_file/1" do
    test "reads a key file as age-keygen writes it", %{tmp_dir: dir} do
      key = key_string()
      {:ok, expected} = Crypt.parse_identity(key)
      path = file!(dir, "key.txt", "# created: 2026-12-16\n# public key: age1pq1…\n#{key}\n")

      assert {:ok, %Identity{} = identity} = Key.read_file(path)
      assert Crypt.key_id(identity) == Crypt.key_id(expected)
      refute inspect(identity) =~ key
    end

    test "every failure is one of two codes, and never carries the file's text", %{tmp_dir: dir} do
      marker = "KEYMARKER" <> Base.encode16(:crypto.strong_rand_bytes(6))
      key = key_string()

      cases = [
        {file!(dir, "garbage", "#{marker}\n"), :identity_file_invalid},
        {file!(dir, "two", "#{key}\n#{key_string()}\n"), :identity_file_invalid},
        {file!(dir, "recipient", "age1pq1#{String.downcase(marker)}\n"), :identity_file_invalid},
        {file!(dir, "empty", ""), :identity_file_invalid},
        {file!(dir, "long", String.duplicate("# #{marker}\n", 6_000) <> key),
         :identity_file_invalid},
        {Path.join(dir, "absent"), :identity_file_unreadable},
        {dir, :identity_file_unreadable}
      ]

      for {path, code} <- cases do
        log = capture_log(fn -> send(self(), {:result, Key.read_file(path)}) end)
        assert_received {:result, result}
        assert result == {:error, code}, path
        refute log =~ marker
      end

      unreadable = file!(dir, "unreadable", key)
      File.chmod!(unreadable, 0o000)

      # Root reads it anyway; the code is checked only where the mode holds.
      case File.read(unreadable) do
        {:error, :eacces} ->
          assert Key.read_file(unreadable) == {:error, :identity_file_unreadable}

        {:ok, _} ->
          :ok
      end
    end
  end

  describe "resolve/1" do
    setup do
      original = Application.get_env(:kiln_cms, KilnCMS.Backups.Crypt)

      on_exit(fn ->
        if original,
          do: Application.put_env(:kiln_cms, KilnCMS.Backups.Crypt, original),
          else: Application.delete_env(:kiln_cms, KilnCMS.Backups.Crypt)
      end)
    end

    defp key_mode!(path, key_id) do
      Application.put_env(:kiln_cms, KilnCMS.Backups.Crypt,
        mode: :key,
        key_id: key_id,
        key_source: {:file, %{"path" => path}}
      )
    end

    test "a key file wins over key mode, and none is :none", %{tmp_dir: dir} do
      key = key_string()
      {:ok, identity} = Crypt.parse_identity(key)
      path = file!(dir, "key.txt", key)

      Application.put_env(:kiln_cms, KilnCMS.Backups.Crypt, mode: :off)
      assert Key.resolve(nil) == :none

      configured = key_string()
      {:ok, configured_identity} = Crypt.parse_identity(configured)
      key_mode!(file!(dir, "configured.txt", configured), Crypt.key_id(configured_identity))

      assert {:ok, from_file} = Key.resolve(path)
      assert Crypt.key_id(from_file) == Crypt.key_id(identity)

      assert {:ok, from_config} = Key.resolve(nil)
      assert Crypt.key_id(from_config) == Crypt.key_id(configured_identity)
    end

    test "a configured key that can't be read now is :key_unreadable", %{tmp_dir: dir} do
      key_mode!(Path.join(dir, "gone.txt"), "sha256:" <> String.duplicate("0", 64))
      assert Key.resolve(nil) == {:error, :key_unreadable}

      # Swapped without a restart: another key than the node booted with.
      key_mode!(file!(dir, "other.txt", key_string()), "sha256:" <> String.duplicate("0", 64))
      assert Key.resolve(nil) == {:error, :key_unreadable}
    end
  end
end
