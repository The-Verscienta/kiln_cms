defmodule KilnCMS.Backups.Before.KeepTest do
  @moduledoc """
  The file a backup is pinned by (#2228, ADR 0099): a marker appears whole or
  not at all, says whose it is, is read without ever blocking, and is deleted
  only while it is exactly the file its owner made, untouched.

  `async: false`: replaces the hard link (`Application.put_env`, VM-wide).
  """
  use ExUnit.Case, async: false

  import KilnCMS.Test.OperationHoldFiles

  alias KilnCMS.Backups.Before
  alias KilnCMS.Backups.Before.Keep

  @stamp "20261101-031700"

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_keep_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "db"))
    original = Application.get_env(:kiln_cms, Before, [])

    on_exit(fn ->
      Application.put_env(:kiln_cms, Before, original)
      File.chmod(Path.join(dir, "db"), 0o700)
      File.rm_rf!(dir)
    end)

    %{db: Path.join(dir, "db"), keep: Keep.path(dir, @stamp)}
  end

  defp names(db), do: db |> File.ls!() |> Enum.sort()

  describe "publish/3" do
    test "a whole marker: its content, mode and fixed mtime, and nothing left beside it",
         %{db: db, keep: keep} do
      token = Keep.token(:hold)
      assert token =~ ~r/\Akiln-keep:v1:hold:[0-9a-f]{32}\z/
      assert Keep.token(:pre_migrate) =~ ~r/\Akiln-keep:v1:pre-migrate:[0-9a-f]{32}\z/

      assert Keep.publish(keep, token) == {:ok, :created}
      assert File.read!(keep) == token
      stat = File.lstat!(keep, time: :posix)
      assert stat.mtime == Keep.mtime()
      assert Bitwise.band(stat.mode, 0o777) == 0o600
      assert names(db) == [Path.basename(keep)]
    end

    test "paused before and after the link, no reader ever sees an empty marker",
         %{db: db, keep: keep} do
      pause_links!()
      token = Keep.token(:hold)
      task = Task.async(fn -> Keep.publish(keep, token) end)

      assert_receive {:linking, pid, ^keep}, 5_000
      assert Keep.owner(keep) == :none
      refute Keep.empty?(keep)
      # What is there is whole already, under a name no reader looks at.
      assert [".kiln-keep." <> _ = temp] = names(db)
      assert File.read!(Path.join(db, temp)) == token

      assert KilnCMS.Backups.Markers.read(Path.dirname(db)) ==
               KilnCMS.Backups.Markers.read(Path.join(db, "nowhere"))

      send(pid, :go)

      assert_receive {:linked, pid, ^keep}, 5_000
      assert Keep.owner(keep) == {:kiln, :hold}
      assert File.read!(keep) == token
      assert File.lstat!(keep, time: :posix).mtime == Keep.mtime()
      send(pid, :go)

      assert Task.await(task) == {:ok, :created}
      assert names(db) == [Path.basename(keep)]
    end

    test "without hard links: refused, nothing is made and nothing is left",
         %{db: db, keep: keep} do
      put_link!(fn _tmp, _keep -> {:error, :enotsup} end)
      assert Keep.publish(keep, Keep.token(:hold)) == {:error, {:link, :enotsup}}
      assert Keep.publish(keep, Keep.token(:hold), lenient?: true) == {:error, {:link, :enotsup}}
      assert names(db) == []
      assert Keep.links?(keep) == false
      assert names(db) == []
    end

    test "an error after the link was made is a success: our token is looked for first",
         %{keep: keep} do
      for error <- [:eexist, :eio] do
        File.rm(keep)

        put_link!(fn tmp, keep ->
          :ok = File.ln(tmp, keep)
          {:error, error}
        end)

        token = Keep.token(:hold)
        assert Keep.publish(keep, token) == {:ok, :created}
        assert File.read!(keep) == token
      end
    end

    test "one with the same token is already there (another attempt): existing, not created",
         %{keep: keep} do
      token = Keep.token(:hold)
      assert Keep.publish(keep, token) == {:ok, :created}
      assert Keep.publish(keep, token) == {:ok, :existing}
    end

    test "anything else there is left alone, whatever it is", %{db: db, keep: keep} do
      for {name, put!, _owner} <- markers() do
        File.rm_rf!(db)
        File.mkdir_p!(db)
        put!.(keep)
        before = snapshot!(keep)

        assert within(fn -> Keep.publish(keep, Keep.token(:hold)) end) == {:error, :taken}, name
        assert snapshot!(keep) == before, name
      end
    end

    test "a directory that can't be written is an error, not a missing hard link",
         %{db: db, keep: keep} do
      File.chmod!(db, 0o500)
      assert Keep.publish(keep, Keep.token(:hold)) == {:error, :eacces}
      assert Keep.links?(keep) == :unknown
    end
  end

  describe "create/2 (a migrate run whose publish/3 failed)" do
    test "creates the same marker, only when nothing is there", %{keep: keep} do
      put_link!(fn _tmp, _keep -> {:error, :enotsup} end)
      token = Keep.token(:pre_migrate)
      assert Keep.create(keep, token) == :ok
      assert Keep.owner(keep) == {:kiln, :pre_migrate}
      assert Keep.create(keep, Keep.token(:pre_migrate)) == {:error, :taken}
      assert File.read!(keep) == token
      assert Keep.remove(keep, token) == :released
    end
  end

  describe "whose a marker is" do
    test "each kind, and reading it never blocks", %{db: db, keep: keep} do
      for {name, put!, owner} <- markers() do
        File.rm_rf!(db)
        File.mkdir_p!(db)
        put!.(keep)

        assert within(fn -> Keep.owner(keep) end) == owner, name

        expected = if match?({:unreadable, _}, owner), do: {:error, :eacces}, else: :other
        token = Keep.token(:hold)
        assert within(fn -> Keep.match(keep, token) end) == expected, name
        assert within(fn -> Keep.ours?(keep, [1, 2, 3, token], nil) end) == false, name

        removed = if expected == :other, do: :kept, else: expected
        assert within(fn -> Keep.remove(keep, token) end) == removed, name
        assert match?({:ok, _}, File.lstat(keep)), "#{name} was deleted"
      end
    end

    test "nothing there", %{keep: keep} do
      assert Keep.owner(keep) == :none
      assert Keep.match(keep, Keep.token(:hold)) == :missing
      assert Keep.remove(keep, Keep.token(:hold)) == :gone
    end

    test "a huge file is read only as far as a token could reach", %{keep: keep} do
      token = Keep.token(:hold)
      plant!(keep, token <> String.duplicate("x", 3_000_000))

      assert {:ok, content, _stat} = Keep.read(keep, 256)
      assert byte_size(content) == 256
      assert Keep.match(keep, token) == :other
      assert Keep.remove(keep, token) == :kept
    end
  end

  describe "remove/3" do
    test "only with the exact token", %{keep: keep} do
      token = Keep.token(:hold)
      {:ok, :created} = Keep.publish(keep, token)
      assert Keep.remove(keep, Keep.token(:hold)) == :kept
      assert Keep.remove(keep, token) == :released
      refute File.exists?(keep)
    end

    test "one an operator touched is theirs, and stays", %{keep: keep} do
      for type <- [:hold, :pre_migrate] do
        File.rm(keep)
        token = Keep.token(type)
        {:ok, :created} = Keep.publish(keep, token)
        {_, 0} = System.cmd("touch", [keep])

        assert Keep.owner(keep) == :operator
        assert Keep.remove(keep, token) == :kept
        assert File.read!(keep) == token
      end
    end

    test "a symlink to exactly its file stays, and so does the file", %{keep: keep} do
      token = Keep.token(:hold)
      target = keep <> ".target"
      plant!(target, token)
      File.ln_s!(target, keep)
      assert Keep.remove(keep, token) == :kept
      assert File.read!(keep) == token
    end

    test "one that can't be read or deleted may still be ours: an error, not kept",
         %{db: db, keep: keep} do
      token = Keep.token(:hold)
      {:ok, :created} = Keep.publish(keep, token)

      # `chmod(1)`, which leaves the mtime alone: `File.chmod/2` sets it to
      # now, which is a touch.
      {_, 0} = System.cmd("chmod", ["0000", keep])
      assert Keep.remove(keep, token) == {:error, :eacces}
      {_, 0} = System.cmd("chmod", ["0600", keep])

      File.chmod!(db, 0o500)
      assert Keep.remove(keep, token) == {:error, :eacces}
      File.chmod!(db, 0o700)

      assert Keep.remove(keep, token) == :released
    end
  end

  describe "what a migrate run recorded (ours?/3, release/1)" do
    defp recorded!(keep, token) do
      {:ok, %{identity: identity, mtime: mtime}} = Keep.identify(keep, token)
      %{pinned_by_us: true, keep: keep, identity: identity, mtime: mtime}
    end

    test "a named token: content and mtime, whatever the device and inode are now",
         %{keep: keep} do
      token = Keep.token(:pre_migrate)
      {:ok, :created} = Keep.publish(keep, token)
      %{identity: [inode, major, minor, ^token], mtime: mtime} = pin = recorded!(keep, token)

      moved = [inode + 1, major + 1, minor + 1, token]
      assert Keep.ours?(keep, moved, mtime)
      # No mtime recorded (an earlier release rewrote the status): the fixed one.
      assert Keep.ours?(keep, moved, nil)
      refute Keep.ours?(keep, moved, mtime + 1)

      File.touch!(keep)
      refute Keep.ours?(keep, pin.identity, mtime)
      refute Keep.ours?(keep, pin.identity, nil)
      assert Keep.release(pin) == :kept

      File.touch!(keep, Keep.mtime())
      assert Keep.release(%{pin | identity: moved}) == :released
    end

    test "a filesystem that keeps another mtime: the one recorded is what counts",
         %{keep: keep} do
      token = Keep.token(:pre_migrate)
      plant!(keep, token)
      File.touch!(keep, 1_700_000_000)
      pin = recorded!(keep, token)

      File.touch!(keep, 1_700_000_100)
      assert Keep.release(pin) == :kept
      File.touch!(keep, 1_700_000_000)
      assert Keep.release(pin) == :released
    end

    test "a bare token from before: inode, device and content, as it always was",
         %{keep: keep} do
      token = String.duplicate("0a", 16)
      File.write!(keep, token)
      %{identity: [inode, major, minor, ^token]} = pin = recorded!(keep, token)
      pin = %{pin | mtime: nil}

      # Never more than before: another device, inode or content is not ours.
      refute Keep.ours?(keep, [inode, major + 1, minor, token], nil)
      refute Keep.ours?(keep, [inode + 1, major, minor, token], nil)
      File.write!(keep, token <> "x")
      assert Keep.release(pin) == :kept

      File.write!(keep, token)
      assert Keep.release(pin) == :released
      assert Keep.release(pin) == :gone
    end

    test "a hold's token is never ours, even recorded exactly", %{keep: keep} do
      token = Keep.token(:hold)
      {:ok, :created} = Keep.publish(keep, token)
      pin = recorded!(keep, token)
      refute Keep.ours?(keep, pin.identity, pin.mtime)
      assert Keep.release(pin) == :kept
      assert File.read!(keep) == token
    end
  end
end
