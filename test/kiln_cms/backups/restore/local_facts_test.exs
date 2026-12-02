defmodule KilnCMS.Backups.Restore.LocalFactsTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.LocalFacts` (part of #2226): whether a set's files
  changed between two looks, the free space, the media storage and the host's
  tools. It is designed not to change anything.

  `async: false`: it changes the VM-wide `KilnCMS.Backups` and storage env,
  and `PATH`.
  """
  use ExUnit.Case, async: false

  import KilnCMS.Test.RestoreFixtures

  alias KilnCMS.Backups.Artifact
  alias KilnCMS.Backups.Restore.{LocalFacts, Set}

  setup do
    for key <- [KilnCMS.Backups, KilnCMS.Storage, KilnCMS.Storage.Local] do
      value = Application.get_env(:kiln_cms, key)

      on_exit(fn ->
        if value,
          do: Application.put_env(:kiln_cms, key, value),
          else: Application.delete_env(:kiln_cms, key)
      end)
    end

    dir = backup_dir!()
    dump!(dir)
    media!(dir, 2)
    {:ok, set} = Set.from_files(dir, stamp())
    %{dir: dir, set: set}
  end

  defp dump(dir), do: Path.join([dir, "db", "kiln-db-#{stamp()}.dump"])
  defp sidecar(dir, kind), do: Path.join([dir, "#{kind}", Artifact.sidecar_name(kind, stamp())])

  defp compare_after(set, kinds, change) do
    before = LocalFacts.files(set, kinds)
    change.()
    LocalFacts.compare(before, LocalFacts.files(set, kinds))
  end

  describe "files/2 and compare/2" do
    test "reading a file isn't a change", %{set: set, dir: dir} do
      assert compare_after(set, [:db, :media], fn -> File.read!(dump(dir)) end) == :same
    end

    test "size, inode, mtime and ctime are each a change", %{set: set, dir: dir} do
      path = dump(dir)
      data = File.read!(path)

      changes = [
        size: fn -> File.write!(path, data <> "x") end,
        # The same content, name and times, in another file.
        inode: fn ->
          %{mtime: mtime} = File.stat!(path, time: :posix)
          File.write!(path <> ".new", data <> "x")
          File.rename!(path <> ".new", path)
          File.touch!(path, mtime)
        end,
        mtime: fn -> File.touch!(path, 1_000_000_000) end
      ]

      for {name, change} <- changes do
        assert compare_after(set, [:db], change) == :changed, "#{name}"
      end
    end

    test "each recorded field decides on its own", %{set: set} do
      before = LocalFacts.files(set, [:db])
      assert before != %{}

      for {path, {:ok, seen}} <- before, {field, value} <- seen do
        changed = Map.put(before, path, {:ok, Map.put(seen, field, {:other, value})})
        assert LocalFacts.compare(before, changed) == :changed, "#{field}"
      end

      [{:ok, seen} | _] = Map.values(before)

      assert seen |> Map.keys() |> Enum.sort() ==
               ~w(ctime inode major_device minor_device mtime size type)a
    end

    test "a changed part, a changed sidecar and a removed file count", %{set: set, dir: dir} do
      part = Path.join([dir, "media", Artifact.part_name(stamp(), 2)])
      assert compare_after(set, [:media], fn -> File.write!(part, "other bytes") end) == :changed

      assert compare_after(set, [:db], fn -> File.write!(sidecar(dir, :db), "x") end) == :changed
      assert compare_after(set, [:db], fn -> File.rm!(dump(dir)) end) == :changed
    end

    test "only the chosen components' files are compared", %{set: set, dir: dir} do
      assert compare_after(set, [:db], fn -> File.write!(sidecar(dir, :media), "x") end) == :same
    end

    test "missing both times is no change; unreadable both times is unknown" do
      assert LocalFacts.compare(%{"a" => {:error, :enoent}}, %{"a" => {:error, :enoent}}) == :same

      assert LocalFacts.compare(%{"a" => {:error, :eacces}}, %{"a" => {:error, :eacces}}) ==
               :unknown

      assert LocalFacts.compare(%{}, %{}) == :unknown
    end

    test "a symlink is looked at, not followed", %{set: set, dir: dir} do
      path = dump(dir)
      File.rename!(path, path <> ".real")
      File.ln_s!(path <> ".real", path)
      assert %{^path => {:ok, %{type: :symlink}}} = LocalFacts.files(set, [:db])
    end
  end

  describe "free_bytes/2" do
    @limits [max_bytes: 10_000, max_lines: 100, timeout: 10_000]
    @good "echo 'Filesystem 1024-blocks Used Available Capacity Mounted on'\n" <>
            "echo '/dev/made-up 100 40 60 40% /'\n"

    # A `df` found before the system's.
    defp df!(dir, body) do
      bin = Path.join(dir, "bin#{System.unique_integer([:positive])}")
      File.mkdir_p!(bin)
      df = script!(bin, "df", body)
      path = System.get_env("PATH")
      on_exit(fn -> System.put_env("PATH", path) end)
      System.put_env("PATH", bin <> ":" <> path)
      df
    end

    test "reads this system's own df, for a directory that exists or not", %{dir: dir} do
      assert {:ok, bytes} = LocalFacts.free_bytes(dir)
      assert bytes > 0

      assert {:ok, _bytes} = LocalFacts.free_bytes(Path.join(dir, "not/there"))
      refute File.exists?(Path.join(dir, "not"))
    end

    test "runs it with the reader's limits and cleared environment", %{dir: dir} do
      for name <- ~w(SECRET_KEY_BASE PGPASSWORD KILN_MADE_UP_SECRET) do
        before = System.get_env(name)

        on_exit(fn ->
          if before, do: System.put_env(name, before), else: System.delete_env(name)
        end)

        System.put_env(name, "ENVMARKER")
      end

      # Answers only when every limit is in place.
      df!(dir, """
      case "$(env)" in *ENVMARKER*) exit 1 ;; esac
      [ "$(ulimit -f) $(ulimit -c) $TMPDIR $(pwd) $LC_ALL" = "0 0 /dev/null / C" ] || exit 1
      [ "$1" = -Pk ] && [ -d "$2" ] && [ $# = 2 ] || exit 1
      echo ROWMARKER >&2
      #{@good}
      """)

      assert LocalFacts.free_bytes(dir) == {:ok, 60 * 1024}
    end

    test "a failed, odd or missing df is unknown, whatever it printed", %{dir: dir} do
      for body <- [@good <> "exit 1\n", "echo ROWMARKER\n", "exit 0\n"] do
        df!(dir, body)
        assert LocalFacts.free_bytes(dir) == :unknown
      end

      System.put_env("PATH", "/nonexistent")
      assert LocalFacts.free_bytes(dir) == :unknown
    end

    test "an endless df stops at its size, and a silent one at its time", %{dir: dir} do
      df = df!(dir, "while :; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx; done\n")
      started = System.monotonic_time(:millisecond)

      assert LocalFacts.free_bytes(dir, Keyword.put(@limits, :timeout, 120_000)) == :unknown
      # Minutes from its time limit, so that isn't what stopped it.
      assert System.monotonic_time(:millisecond) - started < 60_000
      assert_stopped(df)

      df = df!(dir, "sleep 30\n")
      assert LocalFacts.free_bytes(dir, Keyword.put(@limits, :timeout, 300)) == :unknown
      assert_stopped(df)
    end

    defp assert_stopped(script) do
      KilnCMS.Test.Eventually.eventually(
        fn ->
          {out, 0} = System.cmd("/bin/ps", ["-axo", "stat=,command="])

          not Enum.any?(
            String.split(out, "\n"),
            &(String.contains?(&1, script) and not String.starts_with?(&1, "Z"))
          )
        end,
        timeout_ms: 10_000
      )
    end
  end

  describe "media/0" do
    defp local(opts) do
      Application.put_env(:kiln_cms, KilnCMS.Storage, adapter: KilnCMS.Storage.Local)
      Application.put_env(:kiln_cms, KilnCMS.Storage.Local, opts)
    end

    test "names the storage and its layout, never a path" do
      local(root: "/made/up/media/public", private_root: "/made/up/media/private")
      assert LocalFacts.media() == %{storage: :local, layout: :one_root}

      local(root: "/made/up/a/public", private_root: "/made/up/b/private")
      assert LocalFacts.media() == %{storage: :local, layout: :separate}

      local(root: "/made/up/uploads", private_root: "/made/up/private_uploads")
      assert LocalFacts.media() == %{storage: :local, layout: :separate}

      Application.put_env(:kiln_cms, KilnCMS.Storage, adapter: KilnCMS.Storage.S3)
      assert LocalFacts.media() == %{storage: :s3, layout: :not_local}

      Application.put_env(:kiln_cms, KilnCMS.Storage, adapter: __MODULE__)
      assert LocalFacts.media() == %{storage: :other, layout: :unknown}
    end
  end

  describe "host_tools/0" do
    test "says what is on PATH" do
      assert %{tar: true, sha256: true} = LocalFacts.host_tools()

      path = System.get_env("PATH")
      on_exit(fn -> System.put_env("PATH", path) end)
      System.put_env("PATH", "/nonexistent")
      assert LocalFacts.host_tools() == %{tar: false, sha256: false}
    end
  end
end
