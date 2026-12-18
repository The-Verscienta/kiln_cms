defmodule KilnCMS.Backups.CryptConfigTest do
  @moduledoc """
  The backup encryption variables (#2224, ADR 0112):
  `KilnCMS.Backups.Crypt.CryptConfig.read/2` on its own, the real
  `config/runtime.exs` evaluated with them set, and the readers the rest of
  the app uses at run time.

  Parsing a key needs no ML-KEM, so these run everywhere; the capabilities
  are passed in, so the "no ML-KEM" refusal is tested on any node.
  """
  # async: false: the runtime.exs cases set process-wide environment
  # variables, and the run-time cases set the application environment.
  use ExUnit.Case, async: false

  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Crypt.Bech32
  alias KilnCMS.Backups.Crypt.Config, as: CryptConfig
  alias KilnCMS.Crypto.Capabilities

  @moduletag :tmp_dir

  @with_ml_kem %Capabilities{
    openssl: "OpenSSL 3.5.7",
    kems: [:mlkem512, :mlkem768, :mlkem1024],
    signatures: [],
    tls_groups: [],
    ssh_kex: []
  }
  @without_ml_kem %{@with_ml_kem | openssl: "OpenSSL 3.0.13", kems: []}

  @runtime Path.expand("../../../config/runtime.exs", __DIR__)
  @prod_env %{
    "DATABASE_URL" => "ecto://u:p@localhost/db",
    "SECRET_KEY_BASE" => String.duplicate("x", 64),
    "TOKEN_SIGNING_SECRET" => String.duplicate("y", 64)
  }

  defp new_key do
    "age-secret-key-pq-" |> Bech32.encode(:crypto.strong_rand_bytes(32)) |> String.upcase()
  end

  defp recipient_of(key) do
    {:ok, identity} = Crypt.parse_identity(key)
    identity |> Crypt.to_recipient() |> to_string()
  end

  defp read(env, caps \\ @with_ml_kem), do: CryptConfig.read(&Map.get(env, &1), caps)

  describe "read/2" do
    test "nothing set (or blank) is off" do
      assert {:ok, opts} = read(%{})
      assert opts[:mode] == :off

      assert opts[:sources] == %{
               "BACKUP_ENCRYPTION_RECIPIENT" => :default,
               "BACKUP_ENCRYPTION_KEY" => :default
             }

      assert {:ok, [mode: :off] ++ _} = read(%{"BACKUP_ENCRYPTION_KEY" => "  "})
    end

    test "a recipient is recipient mode, with no key source" do
      recipient = recipient_of(new_key())
      assert {:ok, opts} = read(%{"BACKUP_ENCRYPTION_RECIPIENT" => recipient})

      assert opts[:mode] == :recipient
      assert opts[:recipients] == [recipient]
      assert [_] = opts[:recipient_key_ids]
      refute Keyword.has_key?(opts, :key_source)
      assert opts[:sources]["BACKUP_ENCRYPTION_RECIPIENT"] == :env
    end

    test "a key is key mode: the derived recipient and where the key is, never the key" do
      key = new_key()
      assert {:ok, opts} = read(%{"BACKUP_ENCRYPTION_KEY" => key})

      assert opts[:mode] == :key
      assert opts[:recipients] == [recipient_of(key)]
      assert opts[:key_source] == {:env, %{"var" => "BACKUP_ENCRYPTION_KEY"}}
      assert opts[:key_id] =~ ~r/\Asha256:[0-9a-f]{64}\z/
      refute inspect(opts, limit: :infinity) =~ key
      refute inspect(opts, limit: :infinity) =~ String.downcase(key)
    end

    test "_FILE variants read the file; the key file is a source, not a value", %{tmp_dir: dir} do
      key = new_key()
      key_file = Path.join(dir, "backup.key")
      File.write!(key_file, "# created by age-keygen\n#{key}\n")
      recipients_file = Path.join(dir, "recipients.txt")
      offline = recipient_of(new_key())
      File.write!(recipients_file, "# offline key\n#{offline}\n")

      assert {:ok, opts} =
               read(%{
                 "BACKUP_ENCRYPTION_KEY_FILE" => key_file,
                 "BACKUP_ENCRYPTION_RECIPIENT_FILE" => recipients_file
               })

      assert opts[:mode] == :key
      assert opts[:key_source] == {:file, %{"path" => key_file}}
      assert opts[:recipients] == [recipient_of(key), offline]

      assert opts[:sources] == %{
               "BACKUP_ENCRYPTION_RECIPIENT" => :env,
               "BACKUP_ENCRYPTION_KEY" => :env
             }
    end

    test "a variable and its _FILE twin together are refused" do
      key = new_key()

      assert {:error, message} =
               read(%{"BACKUP_ENCRYPTION_KEY" => key, "BACKUP_ENCRYPTION_KEY_FILE" => "/x"})

      assert message =~ "BACKUP_ENCRYPTION_KEY or BACKUP_ENCRYPTION_KEY_FILE, not both"
      refute message =~ key
    end

    test "a malformed value is refused, naming the variable, never the value" do
      key = new_key()
      typo = String.slice(key, 0..-3//1) <> "QQ"

      for {var, value} <- [
            {"BACKUP_ENCRYPTION_KEY", typo},
            {"BACKUP_ENCRYPTION_KEY", recipient_of(key)},
            {"BACKUP_ENCRYPTION_RECIPIENT", key},
            {"BACKUP_ENCRYPTION_RECIPIENT", "age1pq1nope"}
          ] do
        assert {:error, message} = read(%{var => value})
        assert message =~ var
        assert message =~ "Its value is not shown"
        refute message =~ value
      end
    end

    test "an unreadable file is refused with its path" do
      assert {:error, message} = read(%{"BACKUP_ENCRYPTION_KEY_FILE" => "/nonexistent/key"})
      assert message =~ "BACKUP_ENCRYPTION_KEY_FILE names /nonexistent/key"
    end

    test "without ML-KEM, any of them set is refused: no plaintext fallback" do
      assert {:error, message} = read(%{"BACKUP_ENCRYPTION_KEY" => new_key()}, @without_ml_kem)
      assert message =~ "no ML-KEM-768"
      assert message =~ "OpenSSL 3.0.13"
      assert {:ok, opts} = read(%{}, @without_ml_kem)
      assert opts[:mode] == :off
    end
  end

  # #3824, A4: an artifact records at most 16 key ids, so at most 16
  # recipients in all, counted once each, the key's own included.
  describe "read/2: at most 16 recipients" do
    setup do
      %{recipients: for(_ <- 1..17, do: recipient_of(new_key()))}
    end

    test "16 given are accepted; 17 are refused, naming the variable, never a value", %{
      recipients: recipients
    } do
      assert {:ok, opts} =
               read(%{"BACKUP_ENCRYPTION_RECIPIENT" => Enum.join(Enum.take(recipients, 16), ",")})

      assert length(opts[:recipients]) == 16

      joined = Enum.join(recipients, "\n")
      assert {:error, message} = read(%{"BACKUP_ENCRYPTION_RECIPIENT" => joined})
      assert message =~ "BACKUP_ENCRYPTION_RECIPIENT gives 17 recipients; at most 16"
      for recipient <- recipients, do: refute(message =~ recipient)
    end

    test "duplicates count once", %{recipients: recipients} do
      sixteen = Enum.take(recipients, 16)
      text = Enum.join(sixteen ++ sixteen, ",")
      assert {:ok, opts} = read(%{"BACKUP_ENCRYPTION_RECIPIENT" => text})
      assert length(opts[:recipients]) == 16
    end

    test "the key's own recipient counts, once, beside the given ones", %{
      recipients: recipients,
      tmp_dir: dir
    } do
      key = new_key()
      own = recipient_of(key)
      fifteen = Enum.take(recipients, 15)

      assert {:ok, opts} =
               read(%{
                 "BACKUP_ENCRYPTION_KEY" => key,
                 "BACKUP_ENCRYPTION_RECIPIENT" => Enum.join([own | fifteen], ",")
               })

      assert length(opts[:recipients]) == 16

      file = Path.join(dir, "recipients")
      File.write!(file, Enum.join(Enum.take(recipients, 16), "\n"))

      assert {:error, message} =
               read(%{"BACKUP_ENCRYPTION_KEY" => key, "BACKUP_ENCRYPTION_RECIPIENT_FILE" => file})

      assert message =~ "BACKUP_ENCRYPTION_RECIPIENT_FILE gives 17 recipients"
      assert message =~ "with the key's own, from BACKUP_ENCRYPTION_KEY"
      refute message =~ key
    end
  end

  describe "config/runtime.exs" do
    setup do
      vars = CryptConfig.vars() ++ Map.keys(@prod_env)
      saved = Map.new(vars, &{&1, System.get_env(&1)})

      on_exit(fn ->
        Enum.each(saved, fn
          {var, nil} -> System.delete_env(var)
          {var, value} -> System.put_env(var, value)
        end)
      end)

      :ok
    end

    defp eval(vars) do
      Enum.each(CryptConfig.vars(), &System.delete_env/1)
      Enum.each(Map.merge(@prod_env, vars), fn {k, v} -> System.put_env(k, v) end)

      ExUnit.CaptureIO.with_io(:stderr, fn -> Config.Reader.read!(@runtime, env: :prod) end)
      |> elem(0)
      |> get_in([:kiln_cms, KilnCMS.Backups.Crypt])
    end

    test "unset is off; a key is key mode with no key in the config" do
      assert eval(%{})[:mode] == :off

      if Crypt.available?() do
        key = new_key()
        opts = eval(%{"BACKUP_ENCRYPTION_KEY" => key})
        assert opts[:mode] == :key
        refute inspect(opts, limit: :infinity) =~ key
      end
    end

    test "a bad value stops the boot without printing it" do
      value = "age1pq1secretlookingvalue"

      error =
        assert_raise RuntimeError, ~r/BACKUP_ENCRYPTION_RECIPIENT/, fn ->
          eval(%{"BACKUP_ENCRYPTION_RECIPIENT" => value})
        end

      refute Exception.message(error) =~ value
    end

    test "a key pasted into the _FILE variable stops the boot without printing it" do
      key = "AGE-SECRET-KEY-PQ-1QQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQQ"

      error =
        assert_raise RuntimeError, ~r/BACKUP_ENCRYPTION_KEY_FILE/, fn ->
          eval(%{"BACKUP_ENCRYPTION_KEY_FILE" => key})
        end

      refute Exception.message(error) =~ key
      refute Exception.message(error) =~ String.downcase(key)
    end
  end

  describe "at run time" do
    setup do
      saved = Application.get_env(:kiln_cms, KilnCMS.Backups.Crypt)

      on_exit(fn ->
        if saved,
          do: Application.put_env(:kiln_cms, KilnCMS.Backups.Crypt, saved),
          else: Application.delete_env(:kiln_cms, KilnCMS.Backups.Crypt)
      end)

      :ok
    end

    defp configure(env) do
      {:ok, opts} = read(env)
      Application.put_env(:kiln_cms, KilnCMS.Backups.Crypt, opts)
    end

    test "off: nothing configured" do
      Application.delete_env(:kiln_cms, KilnCMS.Backups.Crypt)
      assert CryptConfig.mode() == :off
      refute CryptConfig.configured?()
      assert CryptConfig.recipients() == {:error, :not_configured}
      assert CryptConfig.identity() == {:error, :not_configured}
      assert CryptConfig.key_id() == nil
      assert CryptConfig.recipient_key_ids() == []
    end

    test "recipient mode can't read an identity" do
      configure(%{"BACKUP_ENCRYPTION_RECIPIENT" => recipient_of(new_key())})
      assert CryptConfig.mode() == :recipient
      assert {:ok, [_]} = CryptConfig.recipients()
      assert CryptConfig.identity() == {:error, :not_configured}
    end

    test "key mode reads the key from its file each time and refuses a swapped one", %{
      tmp_dir: dir
    } do
      key = new_key()
      file = Path.join(dir, "key")
      File.write!(file, key)
      configure(%{"BACKUP_ENCRYPTION_KEY_FILE" => file})

      assert {:ok, identity} = CryptConfig.identity()
      assert Crypt.key_id(identity) == CryptConfig.key_id()

      File.write!(file, new_key())
      assert CryptConfig.identity() == {:error, :key_changed}

      File.rm!(file)
      assert CryptConfig.identity() == {:error, :unreadable}
    end

    # #3824: what a backup's start step records.
    test "decision/0: off, the sorted key ids of every recipient, or a refusal naming the variable" do
      Application.delete_env(:kiln_cms, KilnCMS.Backups.Crypt)
      assert CryptConfig.decision() == :off

      key = new_key()
      offline = recipient_of(new_key())
      configure(%{"BACKUP_ENCRYPTION_KEY" => key, "BACKUP_ENCRYPTION_RECIPIENT" => offline})

      KilnCMS.Test.Sealer.use(:fake)
      on_exit(fn -> KilnCMS.Test.Sealer.use(:real) end)

      {:ok, own} = key |> recipient_of() |> Crypt.parse_recipient()
      {:ok, extra} = Crypt.parse_recipient(offline)

      assert {:ok, %{recipients: [^own, ^extra], key_ids: ids}} = CryptConfig.decision()
      assert ids == Enum.sort([Crypt.key_id(own), Crypt.key_id(extra)])

      KilnCMS.Test.Sealer.use(:unavailable)
      assert {:error, {:encryption, message}} = CryptConfig.decision()
      assert message =~ "BACKUP_ENCRYPTION_KEY and BACKUP_ENCRYPTION_RECIPIENT are set"
      assert message =~ "no ML-KEM-768"
      refute message =~ key
      refute message =~ offline
    end

    @tag :tmp_dir
    test "decision/0's refusal names the _FILE variable that was set, not its twin",
         %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "key.txt")
      File.write!(path, new_key())
      configure(%{"BACKUP_ENCRYPTION_KEY_FILE" => path})

      KilnCMS.Test.Sealer.use(:unavailable)
      on_exit(fn -> KilnCMS.Test.Sealer.use(:real) end)

      assert {:error, {:encryption, message}} = CryptConfig.decision()
      assert message =~ "BACKUP_ENCRYPTION_KEY_FILE is set"
      refute message =~ path
    end
  end
end
