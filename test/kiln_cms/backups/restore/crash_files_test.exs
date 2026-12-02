defmodule KilnCMS.Backups.Restore.CrashFilesTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.CrashFiles` (part of #2226): the preflight turns
  off this VM's crash file before it reads a backup, and reads nothing if it
  can't.

  The crashes are real. Each is in a throwaway VM of its own, whose crash
  file goes to the test's directory, and the only process signaled is that
  VM. The backup is made up. Its stand-in `pg_restore` prints a marker and
  then crashes the VM, so the marker is in memory when it crashes. The marker
  is only in those files, so it can't reach the VM in any other way. A control
  with the crash file left on must write one that holds the marker:
  otherwise, no crash file would prove nothing.

  They cover SIGUSR1, a halt with a message and a killed kernel process. They
  don't cover a VM that runs out of memory, or one the operating system
  stops, such as a fault in native code. For those, see the core file tests
  in `KilnCMS.Scripts.BackupOverlayTest`.

  `async: false`: it changes an environment variable, which is VM-wide.
  """
  use ExUnit.Case, async: false

  import KilnCMS.Test.RestoreFixtures

  alias KilnCMS.Backups.Restore.{CrashFiles, Preflight}

  @var "ERL_CRASH_DUMP_SECONDS"

  setup do
    before = System.get_env(@var)

    on_exit(fn ->
      if before, do: System.put_env(@var, before), else: System.delete_env(@var)
    end)

    System.delete_env(@var)
    :ok
  end

  describe "turn_off/1" do
    test "sets this VM to write no crash file, whatever it was set to" do
      for before <- [nil, "", "-1", "60"] do
        if before, do: System.put_env(@var, before), else: System.delete_env(@var)
        assert CrashFiles.turn_off() == :ok
        assert System.get_env(@var) == "0"
      end
    end

    test "a setting that fails, or doesn't take, is an error" do
      assert CrashFiles.turn_off(fn _name, _value -> raise "no" end) == {:error, :crash_files_on}
      assert CrashFiles.turn_off(fn _name, _value -> exit(:no) end) == {:error, :crash_files_on}
      assert CrashFiles.turn_off(fn _name, _value -> :ok end) == {:error, :crash_files_on}

      wrong = fn name, _value -> System.put_env(name, "1") end
      assert CrashFiles.turn_off(wrong) == {:error, :crash_files_on}
    end
  end

  # That it's off before the run and the lock are read is `PreflightTest`'s.
  describe "Preflight.run/2" do
    test "reads nothing when it can't be turned off" do
      test = self()

      assert Preflight.run({:stamp, stamp()},
               # Listing this would fail, if it were reached.
               dir: :not_a_path,
               crash_files: fn -> CrashFiles.turn_off(fn _name, _value -> :ok end) end,
               read_runs: fn _opts -> send(test, :read) end,
               held_stamp: fn -> send(test, :read) end
             ) == {:error, :crash_files_on}

      refute_received :read
    end
  end

  describe "a real crash" do
    for how <- [:signal, :halt, :kernel] do
      test "with the crash file off, #{how} while an archive is read writes none" do
        crashed = crash!(unquote(how), nil)
        assert crashed.read?, crashed.output
        refute crashed.done?, crashed.output
        assert crashed.file == nil
        assert crashed.others == []
      end

      test "control: left on, #{how} while an archive is read writes the marker" do
        crashed = crash!(unquote(how), "fn -> :ok end")
        assert crashed.read?, crashed.output
        refute crashed.done?, crashed.output
        assert is_binary(crashed.file), crashed.output
        assert holds?(crashed.file, crashed.marker)
      end
    end

    test "when it can't be turned off, a crash file holds nothing of the backup" do
      crashed =
        crash!(:after_refusal, "fn -> CrashFiles.turn_off(fn _name, _value -> :ok end) end")

      # It crashed, with its crash file on, after refusing to read anything.
      refute crashed.read?
      assert crashed.output =~ "REFUSED crash_files_on"
      assert is_binary(crashed.file), crashed.output
      refute holds?(crashed.file, crashed.marker)
    end
  end

  # Runs the preflight in a VM of its own and crashes it as `how` says.
  # `crash_files` is the code of its `:crash_files` option, or nil for none:
  # what the command itself does.
  defp crash!(how, crash_files) do
    option = if crash_files, do: ", crash_files: " <> crash_files, else: ""
    dir = backup_dir!()
    marker = "CRASHMARK" <> Base.encode16(:crypto.strong_rand_bytes(9))
    marked = String.duplicate(marker, 50)

    dump!(dir, "PGDMP " <> marked)
    out = Path.join(dir, "crash")
    File.mkdir_p!(out)
    File.write!(Path.join(dir, "marked"), marked)
    pid_file = Path.join(dir, "pid")
    read_file = Path.join(dir, "read")

    # Its one output is the marker. It shows that it got that far with an
    # empty file, which its limits still allow.
    crash =
      case how do
        :signal -> "kill -USR1 \"$(cat '#{pid_file}')\""
        _in_the_vm -> ":"
      end

    stub =
      script!(dir, "pg_restore_crash", """
      case "$1" in
        --version) echo 'pg_restore (PostgreSQL) 17.1'; exit 0 ;;
      esac
      cat '#{dir}/marked'
      : > '#{read_file}'
      sleep 1
      #{crash}
      sleep 20
      """)

    script = Path.join(dir, "crash.exs")

    File.write!(script, """
    alias KilnCMS.Backups.Restore.{CrashFiles, Preflight}
    File.write!(#{inspect(pid_file)}, System.pid())

    crash = fn
      :halt -> :erlang.halt(~c"made-up crash")
      :kernel -> Process.exit(Process.whereis(:application_controller), :kill)
      _other -> :ok
    end

    # Crashes once the archive is being read.
    if #{inspect(how)} in [:halt, :kernel] do
      spawn(fn ->
        wait = fn wait ->
          if File.exists?(#{inspect(read_file)}), do: :ok, else: (Process.sleep(20); wait.(wait))
        end

        wait.(wait)
        Process.sleep(500)
        crash.(#{inspect(how)})
      end)
    end

    result =
      Preflight.run({:stamp, #{inspect(stamp())}},
        dir: #{inspect(dir)},
        pg_restore: #{inspect(stub)},
        database: :unavailable#{option}
      )

    case result do
      {:error, code} -> IO.puts("REFUSED \#{code}")
      {:ok, _report} -> IO.puts("DONE")
    end

    if #{inspect(how)} == :after_refusal, do: crash.(:halt)
    """)

    paths = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])

    {output, status} =
      System.cmd(System.find_executable("elixir"), paths ++ [script],
        cd: out,
        env: [
          {"ERL_CRASH_DUMP", Path.join(out, "crash.dump")},
          {@var, nil},
          {"ERL_CRASH_DUMP_BYTES", nil}
        ],
        stderr_to_stdout: true
      )

    assert status != 0, "it didn't crash: #{output}"

    %{
      marker: marker,
      output: output,
      read?: File.exists?(read_file),
      done?: output =~ "DONE",
      file:
        case File.read(Path.join(out, "crash.dump")) do
          {:ok, data} -> data
          {:error, :enoent} -> nil
        end,
      others: File.ls!(out) -- ["crash.dump"]
    }
  end

  # A crash file holds a binary as base64, or as hex for some terms, starting
  # at any of its bytes.
  defp holds?(data, marker) do
    repeated = String.duplicate(marker, 3)

    encoded =
      for shift <- 0..2 do
        repeated |> binary_part(shift, 24) |> Base.encode64()
      end

    Enum.any?([marker, Base.encode16(marker) | encoded], &String.contains?(data, &1))
  end
end
