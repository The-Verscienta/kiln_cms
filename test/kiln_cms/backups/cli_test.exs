defmodule KilnCMS.Backups.CLITest do
  @moduledoc """
  `KilnCMS.Backups.CLI` (#2234): the commands behind `bin/backup` and
  `mix kiln.backup.*`, their exit codes and JSON, and where each may run.

  Every command runs in text and `--json` mode; the JSON must decode and
  carry the documented keys. `run` tests that start a backup need
  `pg_dump`/`pg_restore` on PATH (`:pg_tools`): `Backups.request/2` checks
  for them, though nothing here runs them (the step queue is not drained).

  `async: false`: it changes the VM-wide `KilnCMS.Backups` env.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureIO

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Checksum, CLI, WorkState}
  alias KilnCMS.Backups.Restore.Preflight
  alias KilnCMS.Test.{BackupDestinations, BackupSchedules}

  @moduletag :capture_log

  @envelope ~w(schema command ok exit_code error)

  setup do
    KilnCMS.Test.RestoreFixtures.keep_env!()
    base = Path.join(System.tmp_dir!(), "kiln_cli_#{System.unique_integer([:positive])}")
    dir = Path.join(base, "backups")
    File.mkdir_p!(Path.join(dir, "db"))
    File.mkdir_p!(Path.join(dir, "media"))

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original, enabled: true, dir: dir, media_dir: nil, keep_days: 14)
    )

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      File.rm_rf!(base)
    end)

    %{base: base, dir: dir}
  end

  defp put_backups(overrides) do
    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(Application.get_env(:kiln_cms, KilnCMS.Backups), overrides)
    )
  end

  # `CLI.main/2`, asserting it wrote nothing to stderr (under rpc that is the
  # server's, not the operator's).
  defp main(argv, opts \\ []) do
    test = self()
    err = capture_io(:stderr, fn -> send(test, {:main, CLI.main(argv, opts)}) end)
    assert err == ""
    assert_received {:main, {code, output}}
    {code, IO.iodata_to_binary(output)}
  end

  defp json(argv, opts \\ []) do
    {code, output} = main(argv ++ ["--json"], opts)
    assert String.ends_with?(output, "\n")
    decoded = Jason.decode!(output)
    for key <- @envelope, do: assert(Map.has_key?(decoded, key), "missing #{key}")
    assert decoded["schema"] == 1
    assert decoded["exit_code"] == code
    assert decoded["ok"] == (code == 0)
    {code, decoded}
  end

  defp keys!(decoded, keys), do: for(key <- keys, do: assert(Map.has_key?(decoded, key), key))

  defp sha(data), do: :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower)

  defp import!(stamp, artifacts, attrs \\ %{}) do
    Backups.import_run!(
      Map.merge(
        %{
          stamp: stamp,
          trigger: "cron",
          status: :succeeded,
          components: artifacts |> Enum.map(& &1.kind) |> Enum.uniq(),
          started_at: stamp |> Artifact.parse_stamp() |> elem(1),
          artifacts: artifacts
        },
        attrs
      ),
      actor: Backups.system()
    )
  end

  # A verifiable media backup on disk and its row.
  defp media!(dir, stamp) do
    name = "kiln-media-#{stamp}.tar.gz"
    data = :crypto.strong_rand_bytes(300)
    File.write!(Path.join([dir, "media", name]), data)

    :ok =
      Checksum.write_sidecar(Path.join([dir, "media", Artifact.sidecar_name(:media, stamp)]), [
        {name, sha(data)}
      ])

    import!(stamp, [
      %{kind: :media, name: name, bytes: byte_size(data), sha256: sha(data), verified: true}
    ])
  end

  describe "usage errors exit 2" do
    for argv <- [
          [],
          ["bogus"],
          ["list", "--nope"],
          ["list", "--limit", "0"],
          ["list", "--limit", "101"],
          ["list", "--limit", "x"],
          ["list", "extra"],
          ["verify"],
          ["verify", "2026-bad"],
          ["verify", "20261118-031700", "b"],
          ["verify", "$(id)"],
          ["verify", "20261118-031700", "--identity-file", "key.txt"],
          ["verify", "20261118-031700", "--identity-file", ""],
          ["verify", "20261118-031700", "--identity-file"],
          ["preflight", "20261118-031700", "--identity-file", "./key.txt"],
          ["preflight"],
          ["preflight", "2026-bad"],
          ["preflight", "/var/backups/kiln"],
          ["preflight", "20261118-031700", "b"],
          ["preflight", "20261118-031700", "--components", "db,db"],
          ["preflight", "20261118-031700", "--components", "disk"],
          ["preflight", "20261118-031700", "--components", ""],
          ["preflight", "20261118-031700", "--dir", "/tmp"],
          ["run", "--components", "db,db"],
          ["run", "--components", "disk"],
          ["run", "--components", ""],
          ["run", "--timeout", "60"],
          ["run", "--wait", "--timeout", "0"],
          ["prune", "--apply"],
          ["prune", "--delete"],
          ["prune", "--force"],
          ["rescan", "now"],
          ["--json", "run"]
        ] do
      test "#{inspect(argv)}" do
        argv = unquote(argv)
        {2, text} = main(argv)
        if "--json" not in argv, do: assert(text =~ "Usage:")

        {2, decoded} = json(argv)
        assert %{"code" => "usage", "message" => _} = decoded["error"]
      end
    end

    test "an age secret key in an argument is never repeated (#3824)" do
      key = "AGE-SECRET-KEY-PQ-1" <> String.duplicate("QPZRY9X8", 8)

      for argv <- [
            ["verify", key],
            ["verify", String.downcase(key)],
            ["verify", "AGE-SECRET-KEY-1" <> String.duplicate("QPZRY9X8", 7)],
            ["list", key],
            [key]
          ] do
        {2, text} = main(argv)
        {2, decoded} = json(argv)

        for output <- [text, Jason.encode!(decoded)] do
          refute output =~ ~r/QPZRY9X8/i
          assert output =~ "looks like an age secret key (not printed)"
        end
      end

      # A second positional argument isn't repeated at all.
      {2, text} = main(["preflight", "20261118-031700", key])
      refute text =~ ~r/QPZRY9X8/i

      # Anything else is still quoted.
      {2, text} = main(["verify", "2026-bad"])
      assert text =~ ~s("2026-bad")
    end

    test "prune's usage says where a real prune runs" do
      {2, text} = main(["prune", "--apply"])
      assert text =~ "a real prune\n      runs inside every backup (bin/backup run)"
    end
  end

  test "help, --help and -h exit 0 with the usage" do
    for argv <- [["help"], ["--help"], ["-h"], ["list", "--help"]] do
      assert {0, "Usage:" <> _} = main(argv)
    end

    assert {0, "Usage:\n  mix kiln.backup.list" <> _} = main(["help"], mode: :mix)
  end

  describe "parse/1" do
    test "returns the command and its arguments, reading nothing" do
      assert {:ok, :list, %{limit: 20, json: false}} = CLI.parse(["list"])

      assert {:ok, :verify, %{target: {:stamp, "20261118-031700"}}} =
               CLI.parse(["verify", "20261118-031700"])

      id = Ecto.UUID.generate()

      assert {:ok, :verify, %{target: {:id, ^id}, json: true}} =
               CLI.parse(["verify", id, "--json"])

      assert {:ok, :run, %{components: ["db"], wait: true, timeout_s: 60}} =
               CLI.parse(["run", "--components", "db", "--wait", "--timeout", "60"])

      assert {:usage, _} = CLI.parse(["--json", "list"])
    end

    test "preflight takes a stamp or an id, and the components to check" do
      assert {:ok, :preflight,
              %{target: {:stamp, "20261118-031700"}, components: nil, json: false}} =
               CLI.parse(["preflight", "20261118-031700"])

      id = Ecto.UUID.generate()

      assert {:ok, :preflight, %{target: {:id, ^id}, components: [:db, :media], json: true}} =
               CLI.parse(["preflight", id, "--components", "db, media", "--json"])
    end

    test "run and preflight share the component rules; run's errors haven't changed" do
      for {text, message} <- [
            {"", "--components takes a list like db,media"},
            {"db,", "--components takes a list like db,media"},
            {"disk", "--components names db and media only"},
            {"db,db", "--components names each component once"}
          ] do
        assert CLI.parse(["run", "--components", text]) == {:usage, "run: " <> message}

        assert CLI.parse(["preflight", "20261118-031700", "--components", text]) ==
                 {:usage, "preflight: " <> message}
      end
    end

    test "what was typed is shown with its control characters escaped" do
      for argv <- [["preflight", "a\e[31m\nb"], ["preflight", "x", "--a\e[31m\nb"]] do
        {2, text} = main(argv)
        refute text =~ "\e"
        refute text =~ "[31m\nb"
      end
    end
  end

  describe "mode guards" do
    test "under eval, run, rescan and prune are refused, and nothing is called" do
      test = self()
      rescan = fn _actor, _opts -> send(test, :rescanned) end
      retention = fn _dir, _opts -> send(test, :retention) end

      for command <- ~w(run rescan prune) do
        assert {1, text} = main([command], mode: :eval, rescan: rescan, retention: retention)
        assert text =~ "needs the running application"

        {1, decoded} = json([command], mode: :eval, rescan: rescan, retention: retention)
        assert decoded["error"]["code"] == "needs_running_node"
      end

      refute_received :rescanned
      refute_received :retention
      assert Backups.in_flight() == nil
    end

    test "under rpc, verify is refused with 2" do
      assert {2, text} = main(["verify", "20261118-031700"], mode: :rpc)
      assert text =~ "runs beside the application"

      {2, decoded} = json(["verify", "20261118-031700"], mode: :rpc)
      assert decoded["error"]["code"] == "runs_beside_node"
    end

    test "under rpc, preflight is refused the same way before it reads anything" do
      test = self()

      opts = [
        mode: :rpc,
        preflight: fn _target, _opts -> send(test, :preflight) end,
        read_runs: fn _opts -> send(test, :read) end
      ]

      assert {2, text} = main(["preflight", "20261118-031700"], opts)
      assert text =~ "preflight runs beside the application"

      {2, decoded} = json(["preflight", "20261118-031700"], opts)
      assert decoded["error"]["code"] == "runs_beside_node"
      refute Map.has_key?(decoded, "checks")

      refute_received :preflight
      refute_received :read
    end
  end

  describe "list" do
    test "shows each run's presence", %{dir: dir} do
      here = media!(dir, "20261118-031700")

      gone =
        import!("20261117-031700", [
          %{kind: :db, name: "kiln-db-20261117-031700.dump", bytes: 5, sha256: sha("x")}
        ])

      {0, text} = main(["list"])
      assert text =~ ~r/20261118-031700\s+succeeded\s+imported\s+media\s+present/
      assert text =~ ~r/20261117-031700\s+succeeded\s+imported\s+db\s+missing/

      {0, decoded} = json(["list"])
      keys!(decoded, ~w(limit runs in_flight))
      assert decoded["in_flight"] == nil
      assert [first, second] = decoded["runs"]

      keys!(first, ~w(id stamp status origin trigger components started_at finished_at error
                      offsite_status dir_id presence in_flight resumable artifacts))

      assert %{"id" => id, "presence" => "present", "in_flight" => false} = first
      assert id == here.id
      assert %{"id" => gone_id, "presence" => "missing"} = second
      assert gone_id == gone.id

      assert [artifact] = first["artifacts"]
      keys!(artifact, ~w(kind name bytes verified sha256 parts presence gone))
    end

    test "--limit 1 returns one run", %{dir: dir} do
      media!(dir, "20261118-031700")
      media!(dir, "20261117-031700")

      {0, decoded} = json(["list", "--limit", "1"])
      assert [%{"stamp" => "20261118-031700"}] = decoded["runs"]
    end

    test "no runs" do
      assert {0, "No backups recorded.\n"} = main(["list"])
    end

    @tag :pg_tools
    test "shows what is running while the lock is held" do
      {:ok, %{status: :started}} = Backups.request([trigger: "console"], Backups.system())

      {0, decoded} = json(["list"])
      keys!(decoded["in_flight"], ~w(chain stamp resume trigger step part phase acquired_at
                                     components waiting))
      assert %{"trigger" => "console", "step" => "start"} = decoded["in_flight"]

      assert {0, "Running now: " <> _} = main(["list"])
    end

    test "a database that can't be reached says so" do
      refusing = fn _opts -> {:error, %DBConnection.ConnectionError{message: "refused"}} end

      {1, text} = main(["list"], read_runs: refusing)
      assert text =~ "the database is unreachable"

      wrapped = fn _opts ->
        {:error, Ash.Error.to_error_class(%DBConnection.ConnectionError{message: "refused"})}
      end

      {1, decoded} = json(["list"], read_runs: wrapped)
      assert decoded["error"]["code"] == "database_unreachable"
    end

    test "another read failure is reported as one" do
      {1, decoded} = json(["list"], read_runs: fn _opts -> {:error, :boom} end)
      assert decoded["error"]["code"] == "read_failed"
    end
  end

  describe "run" do
    @describetag :pg_tools

    test "starts a backup as the console" do
      {0, text} = main(["run", "--components", "db"])
      assert text =~ "Backup started (chain "
      assert %{trigger: "console", chain: chain} = Backups.in_flight()

      assert [%{args: %{"components" => ["db"]}}] =
               KilnCMS.Test.BackupChain.step_jobs(chain: chain)
    end

    test "--json reports the chain" do
      {0, decoded} = json(["run"])
      keys!(decoded, ~w(status chain stamp components waited outcome run))
      assert %{"status" => "started", "waited" => false, "outcome" => nil} = decoded
      assert decoded["chain"] == Backups.in_flight().chain
    end

    test "a second request is queued, and exits 0" do
      {0, _} = main(["run"])
      {0, decoded} = json(["run"])
      assert decoded["status"] == "queued"
    end

    test "a fresh request behind a queued resume is queue_busy, 1", %{dir: dir} do
      stamp = "20261101-101010"

      run =
        Backups.start_run!(%{stamp: stamp, trigger: "manual", components: [:db]},
          actor: Backups.system()
        )

      Backups.fail_run!(run, %{error: "tar exited 2"}, actor: Backups.system())
      work = WorkState.path(dir, stamp)
      File.mkdir_p!(work)
      :ok = WorkState.write(work, WorkState.new(stamp))

      {:ok, %{status: :started}} = Backups.request([], Backups.system())
      {:ok, %{status: :queued}} = Backups.request([resume: stamp], Backups.system())

      {1, text} = main(["run"])
      assert text =~ "a resume of #{stamp} is queued"

      {1, decoded} = json(["run"])
      assert decoded["error"]["code"] == "queue_busy"
    end

    test "--wait follows the backup to its end" do
      ok = fn _chain, opts ->
        assert opts[:timeout] <= 10_000
        :ok
      end

      {0, decoded} = json(["run", "--wait"], await: ok)
      assert %{"waited" => true, "outcome" => "succeeded"} = decoded
    end

    test "--wait on a backup that ends canceled exits 1" do
      canceled = fn _chain, _opts -> {:error, :canceled} end
      {1, decoded} = json(["run", "--wait"], await: canceled)
      assert %{"outcome" => "canceled", "error" => %{"code" => "canceled"}} = decoded
    end

    test "--wait stops at --timeout" do
      slow = fn _chain, _opts ->
        Process.sleep(50)
        {:error, :timeout}
      end

      {1, decoded} = json(["run", "--wait", "--timeout", "1"], await: slow)
      assert %{"outcome" => "timeout", "error" => %{"code" => "timeout"}} = decoded
    end

    test "--wait stops within a chunk once the caller is gone, printing nothing" do
      caller = spawn(fn -> :ok end)
      ref = Process.monitor(caller)
      test = self()

      await = fn _chain, _opts ->
        send(test, :awaited)
        {:error, :timeout}
      end

      assert {1, ""} = main(["run", "--wait"], await: await, caller_ref: ref)
      refute_received :awaited
    end

    test "--wait on a queued request exits 1 with code queued, and never waits" do
      {0, _} = main(["run"])
      test = self()
      await = fn _chain, _opts -> send(test, :awaited) end

      {1, decoded} = json(["run", "--wait"], await: await)

      assert %{"status" => "queued", "error" => %{"code" => "queued", "message" => message}} =
               decoded

      assert message =~ "queued behind the running backup"
      refute_received :awaited
    end

    test "--wait on a folded request exits 1 with code not_started, and never waits" do
      {0, _} = main(["run"])
      {0, _} = main(["run"])
      test = self()
      await = fn _chain, _opts -> send(test, :awaited) end

      {1, decoded} = json(["run", "--wait"], await: await)

      assert %{"status" => "folded", "error" => %{"code" => "not_started", "message" => message}} =
               decoded

      assert message =~ "already queued behind the running one"
      refute_received :awaited
    end
  end

  test "run with backups turned off is refused" do
    put_backups(enabled: false)

    {1, text} = main(["run"])
    assert text =~ "BACKUP_ENABLED=false"

    {1, decoded} = json(["run"])
    assert decoded["error"]["code"] == "disabled"
  end

  describe "preflight" do
    @stamp "20261118-031700"

    test "a backup with nothing against it exits 0, and the JSON says what that means",
         %{dir: dir} do
      run = media!(dir, @stamp)

      {0, text} = main(["preflight", @stamp])
      assert text =~ "Backup: no blockers found"
      assert text =~ "In-app restore: not available"
      assert text =~ KilnCMS.Backups.Restore.Report.exit_meaning()

      {0, decoded} = json(["preflight", run.id])

      keys!(decoded, ~w(checks_finished in_app_restore_available backup runbook in_app
                        unknown_count set components checks facts exit_meaning))

      assert %{
               "command" => "preflight",
               "ok" => true,
               "error" => nil,
               "checks_finished" => true,
               "in_app_restore_available" => false,
               "backup" => %{"result" => "no_blockers_found"},
               "in_app" => %{"result" => "blocked"},
               "components" => ["media"]
             } = decoded

      assert decoded["unknown_count"] > 0
      refute Map.has_key?(decoded, "ready")

      keys!(
        hd(decoded["checks"]),
        ~w(id section component file result known code detail values count)
      )
    end

    test "--identity-file reaches the preflight, and a bad one exits 1 (#3824)", %{
      dir: dir,
      base: base
    } do
      media!(dir, @stamp)
      key_file = Path.join(base, "key.txt")
      File.write!(key_file, "KEYMARKER\n")
      test = self()

      passthrough = fn target, opts ->
        send(test, {:preflight_opts, opts})
        Preflight.run(target, opts)
      end

      {1, decoded} =
        json(["preflight", @stamp, "--identity-file", key_file], preflight: passthrough)

      assert_received {:preflight_opts, opts}
      assert opts[:identity_file] == key_file
      assert decoded["error"]["code"] == "identity_file_invalid"
      refute inspect(decoded) =~ "KEYMARKER"
    end

    test "a blocked backup exits 1, with its blocks in the checks", %{dir: dir} do
      media!(dir, @stamp)
      File.write!(Path.join([dir, "media", "kiln-media-#{@stamp}.tar.gz"]), "changed")

      {1, text} = main(["preflight", @stamp])
      assert text =~ "Backup: blocked"
      refute text =~ "error:"

      {1, decoded} = json(["preflight", @stamp])
      assert %{"ok" => false, "error" => nil, "backup" => %{"result" => "blocked"}} = decoded

      assert Enum.any?(
               decoded["checks"],
               &(&1["code"] == "checksum_changed" and &1["result"] == "block")
             )
    end

    test "without a database it checks the files and exits 1", %{dir: dir} do
      media!(dir, @stamp)
      {1, decoded} = json(["preflight", @stamp], database: :unavailable)

      assert %{"ok" => false, "checks_finished" => false, "error" => nil} = decoded
      assert Enum.any?(decoded["checks"], &(&1["code"] == "checksum_matches"))

      assert %{"known" => false, "value" => nil, "code" => "unreachable"} =
               decoded["facts"]["database"]["server"]
    end

    test "asking for a component it doesn't have exits 1", %{dir: dir} do
      media!(dir, @stamp)
      {1, decoded} = json(["preflight", @stamp, "--components", "db,media"])
      assert Enum.any?(decoded["checks"], &(&1["code"] == "component_missing"))
      assert {0, _} = main(["preflight", @stamp, "--components", "media"])
    end

    test "each way it can't run has a code, a message and exit 1" do
      assert {1, %{"error" => %{"code" => "not_found"}}} = json(["preflight", @stamp])

      for code <- [
            :not_found,
            :not_found_here,
            :id_needs_database,
            :read_refused,
            :crash_files_on,
            :deadline,
            :internal
          ] do
        opts = [preflight: fn {:stamp, @stamp}, _opts -> {:error, code} end]
        {1, decoded} = json(["preflight", @stamp], opts)
        assert decoded["error"]["code"] == Atom.to_string(code)
        assert byte_size(decoded["error"]["message"]) > 10

        {1, text} = main(["preflight", @stamp], opts)
        assert text =~ "error: " <> decoded["error"]["message"]
      end
    end

    test "an unknown run id is not said to have no files under its stamp (#3561)" do
      id = Ecto.UUID.generate()

      assert {1, %{"error" => %{"code" => "not_found", "message" => message}}} =
               json(["preflight", id])

      assert message == "no backup with id #{id} is recorded"
      refute message =~ "stamp"

      assert {1, %{"error" => %{"message" => message}}} = json(["preflight", @stamp])

      assert message ==
               "no backup #{@stamp} is recorded, and this backup directory holds no files " <>
                 "under its stamp"
    end

    test "the help says what it checks and what exit 0 means, in both forms" do
      for {mode, name} <- [{:eval, "bin/backup preflight"}, {:mix, "mix kiln.backup.preflight"}] do
        {0, help} = main(["help"], mode: mode)

        assert help =~
                 name <> " <stamp|id> [--components db,media] [--identity-file PATH] [--json]"

        assert help =~ "restores nothing"
        one_line = String.replace(help, ~r/\s+/, " ")
        assert one_line =~ KilnCMS.Backups.Restore.Report.exit_meaning()
      end
    end

    test "runs under eval and mix" do
      for mode <- [:eval, :mix] do
        assert {1, _} = main(["preflight", @stamp], mode: mode)
      end
    end
  end

  describe "verify" do
    test "by stamp and by id", %{dir: dir} do
      run = media!(dir, "20261118-031700")

      {0, text} = main(["verify", run.stamp])
      assert text =~ "Backup 20261118-031700 verified here (1 file(s) hashed)."

      {0, decoded} = json(["verify", run.id])
      keys!(decoded, ~w(run verified hashed failed dir_id_mismatch dir_id_error artifacts checks))
      assert %{"verified" => true, "hashed" => 1} = decoded
      keys!(hd(decoded["checks"]), ~w(kind file check result code detail))
      keys!(hd(decoded["artifacts"]), ~w(kind name recorded_verified result))
    end

    test "a changed file exits 1", %{dir: dir} do
      run = media!(dir, "20261118-031700")
      File.write!(Path.join([dir, "media", "kiln-media-#{run.stamp}.tar.gz"]), "changed")

      {1, text} = main(["verify", run.stamp])
      assert text =~ "NOT verified"

      {1, decoded} = json(["verify", run.stamp])
      assert decoded["error"]["code"] == "not_verified"
    end

    test "nothing on this host's disk is not a pass" do
      import!("20261118-031700", [
        %{
          kind: :media,
          name: "kiln-media-20261118-031700.tar.gz",
          bytes: 3,
          sha256: sha("abc"),
          verified: true,
          destinations: %{"local" => %{"status" => "pruned"}}
        }
      ])

      {1, decoded} = json(["verify", "20261118-031700"])
      assert %{"hashed" => 0, "failed" => 0, "error" => %{"code" => "nothing_local"}} = decoded
    end

    test "an unknown backup exits 1" do
      {1, decoded} = json(["verify", "20261118-031700"])
      assert decoded["error"]["code"] == "not_found"
      assert {1, _} = main(["verify", Ecto.UUID.generate()])
    end

    test "a backup lock that can't be read refuses with lock_unreadable", %{dir: dir} do
      run = media!(dir, "20261118-031700")
      unreadable = fn -> {:error, :boom} end

      {1, text} = main(["verify", run.stamp], held_stamp: unreadable)
      assert text =~ "the backup lock couldn't be read"

      {1, decoded} = json(["verify", run.stamp], held_stamp: unreadable)
      assert %{"error" => %{"code" => "lock_unreadable"}} = decoded
      refute Map.has_key?(decoded, "checks")
    end

    test "a database that can't be reached says so" do
      refusing = fn _opts -> {:error, %DBConnection.ConnectionError{message: "refused"}} end
      {1, decoded} = json(["verify", "20261118-031700"], read_runs: refusing)
      assert decoded["error"]["code"] == "database_unreachable"
    end
  end

  describe "verify --identity-file (#3824)" do
    alias KilnCMS.Backups.Crypt
    alias KilnCMS.Backups.Crypt.Bech32
    alias KilnCMS.Test.FakeAge

    @stamp "20261118-031700"

    setup %{base: base} do
      key =
        "age-secret-key-pq-" |> Bech32.encode(:crypto.strong_rand_bytes(32)) |> String.upcase()

      {:ok, identity} = Crypt.parse_identity(key)
      key_file = Path.join(base, "key.txt")
      File.write!(key_file, key <> "\n")
      %{key: key, identity: identity, key_file: key_file}
    end

    # An encrypted media part: decrypted in full, never listed.
    defp encrypted_media!(dir, data) do
      name = "kiln-media-#{@stamp}.tar.gz.age"
      File.write!(Path.join([dir, "media", name]), data)

      :ok =
        Checksum.write_sidecar(Path.join([dir, "media", Artifact.sidecar_name(:media, @stamp)]), [
          {name, sha(data)}
        ])

      import!(@stamp, [
        %{
          kind: :media,
          name: name,
          bytes: byte_size(data),
          sha256: sha(data),
          verified: true,
          encrypted?: true
        }
      ])
    end

    defp seams(test) do
      [
        decryptor: FakeAge.decryptor(),
        crash_files: fn ->
          send(test, :crash_files_off)
          :ok
        end
      ]
    end

    test "decrypts with the key file, with crash files off first", ctx do
      encrypted_media!(ctx.dir, FakeAge.encrypt("media bytes", ctx.identity))

      {0, decoded} = json(["verify", @stamp, "--identity-file", ctx.key_file], seams(self()))
      assert_received :crash_files_off
      assert %{"verified" => true} = decoded

      assert [%{"check" => "decrypt", "result" => "ok", "code" => nil}] =
               Enum.filter(decoded["checks"], &(&1["check"] == "decrypt"))

      {0, text} = main(["verify", @stamp, "--identity-file", ctx.key_file], seams(self()))
      assert text =~ "decrypts with the key"
      refute text =~ ctx.key
    end

    test "the wrong key exits 1 and names the key it needs", ctx do
      needed = "sha256:" <> String.duplicate("ab", 32)
      encrypted_media!(ctx.dir, FakeAge.encrypt("media bytes", needed))

      {1, decoded} = json(["verify", @stamp, "--identity-file", ctx.key_file], seams(self()))
      assert decoded["error"]["code"] == "not_verified"

      assert [%{"result" => "failed", "code" => "wrong_key_or_damaged"}] =
               Enum.filter(decoded["checks"], &(&1["check"] == "decrypt"))
    end

    test "a key that was asked for but couldn't decrypt exits 1, never verified", ctx do
      encrypted_media!(ctx.dir, FakeAge.encrypt("media bytes", ctx.identity))

      no_ml_kem =
        Keyword.put(seams(self()), :decryptor, FakeAge.decryptor(unavailable: true))

      {1, decoded} = json(["verify", @stamp, "--identity-file", ctx.key_file], no_ml_kem)
      assert %{"verified" => false, "error" => %{"code" => "not_verified"}} = decoded

      assert [%{"result" => "failed", "code" => "no_ml_kem"}] =
               Enum.filter(decoded["checks"], &(&1["check"] == "decrypt"))

      {1, text} = main(["verify", @stamp, "--identity-file", ctx.key_file], no_ml_kem)
      assert text =~ "NOT verified"
    end

    test "a key file that isn't a key exits 1 and never shows its text", ctx do
      encrypted_media!(ctx.dir, FakeAge.encrypt("media bytes", ctx.identity))
      marker = "KEYMARKER#{System.unique_integer([:positive])}"
      File.write!(ctx.key_file, marker <> "\n")

      {1, decoded} = json(["verify", @stamp, "--identity-file", ctx.key_file], seams(self()))
      assert decoded["error"]["code"] == "identity_file_invalid"
      refute inspect(decoded) =~ marker

      {1, text} = main(["verify", @stamp, "--identity-file", ctx.key_file], seams(self()))
      assert text =~ "--identity-file"
      refute text =~ marker
      refute text =~ ctx.key_file

      missing = Path.join(ctx.base, "absent.txt")
      {1, decoded} = json(["verify", @stamp, "--identity-file", missing], seams(self()))
      assert decoded["error"]["code"] == "identity_file_unreadable"
    end

    test "crash files that stay on stop it before the key is read", ctx do
      encrypted_media!(ctx.dir, FakeAge.encrypt("media bytes", ctx.identity))
      on = [crash_files: fn -> {:error, :crash_files_on} end, decryptor: FakeAge.decryptor()]

      {1, decoded} = json(["verify", @stamp, "--identity-file", ctx.key_file], on)
      assert decoded["error"]["code"] == "crash_files_on"
      refute Map.has_key?(decoded, "checks")
    end

    test "without a key nothing is decrypted and crash files are left alone", ctx do
      encrypted_media!(ctx.dir, FakeAge.encrypt("media bytes", ctx.identity))
      {0, decoded} = json(["verify", @stamp], seams(self()))
      refute_received :crash_files_off
      refute Enum.any?(decoded["checks"], &(&1["check"] == "decrypt"))
    end
  end

  describe "prune" do
    # Two old dumps the policy deletes and a new one it keeps.
    defp old_units!(dir) do
      day = 86_400
      now = System.os_time(:second)

      for {stamp, age_days} <- [
            {"20260101-000000", 90},
            {"20260102-000000", 89},
            {"20261118-000000", 0}
          ] do
        path = Path.join([dir, "db", "kiln-db-#{stamp}.dump"])
        File.write!(path, "dump #{stamp}")
        File.touch!(path, now - age_days * day)
      end
    end

    defp listing(dir) do
      for sub <- ["", "db", "media"], name <- File.ls!(Path.join(dir, sub)), into: %{} do
        path = Path.join([dir, sub, name])
        {Path.join(sub, name), File.stat!(path, time: :posix).mtime}
      end
    end

    test "reports what retention would delete, and deletes nothing", %{dir: dir} do
      old_units!(dir)
      # The first pass imports the cron-made dumps; compare after it.
      {_code, _} = main(["prune"])
      before = listing(dir)

      {0, text} = main(["prune"])

      assert String.starts_with?(
               text,
               "Report only — nothing is deleted. A real prune runs inside every backup (bin/backup run).\n"
             )

      assert text =~ "db/kiln-db-20260101-000000.dump  (expired)"

      {0, decoded} = json(["prune"])
      keys!(decoded, ~w(report_only would_delete kept last_good destinations in_flight))
      assert decoded["report_only"] == true

      stamps = Enum.map(decoded["would_delete"], & &1["stamp"])
      assert "20260101-000000" in stamps
      keys!(hd(decoded["would_delete"]), ~w(stamp kind sub files reason_code))

      assert listing(dir) == before
      refute Enum.any?(Map.keys(listing(dir)), &String.ends_with?(&1, [".good", ".hold"]))

      for run <- Backups.list_runs!(actor: Backups.system()), artifact <- run.artifacts do
        refute get_in(artifact.destinations, ["local", "status"]) == "pruned"
      end
    end

    test "passes retention exactly [dry_run: true]", %{dir: dir} do
      test = self()

      retention = fn given_dir, opts ->
        send(test, {:retention, given_dir, opts})
        {:ok, %{plan: %{delete: [], keep: [], last_good: %{db: nil, media: nil}}}}
      end

      {0, _} = main(["prune"], retention: retention)
      assert_received {:retention, ^dir, [dry_run: true]}

      {0, _} = main(["prune", "--dry-run"], retention: retention)
      assert_received {:retention, ^dir, [dry_run: true]}
    end

    test "a retention that can't plan exits 1" do
      retention = fn _dir, _opts -> {:error, {:read_runs, :boom}} end

      {1, text} = main(["prune"], retention: retention)
      assert text =~ "couldn't plan"

      {1, decoded} = json(["prune"], retention: retention)
      assert %{"error" => %{"code" => "read_runs"}, "would_delete" => nil} = decoded
    end

    @tag :tmp_dir
    test "each enabled destination's pruning state", %{tmp_dir: tmp_dir} do
      put_backups(local_destination_roots: [tmp_dir])
      site = Path.join(tmp_dir, "site")
      inner = Path.join(site, "inner")
      File.mkdir_p!(inner)
      admin = BackupSchedules.platform_admin()

      on = BackupDestinations.destination!(%{name: "On"}, admin)
      off = BackupDestinations.destination!(%{name: "Off", prune: false}, admin)

      blocked =
        Backups.create_backup_destination!(
          %{name: "Outer", kind: "local", settings: %{"path" => site}},
          actor: admin
        )

      # Disabled, so not reported, but it still overlaps the outer one. Seeded:
      # the create validation refuses an overlapping place, and this is the
      # row an older release (or a later edit of the outer one's peers) left.
      Ash.Seed.seed!(KilnCMS.Backups.DestinationConfig, %{
        name: "Inner",
        kind: "local",
        settings: %{"path" => inner},
        enabled: false
      })

      retention = fn _dir, _opts ->
        {:ok, %{plan: %{delete: [], keep: [], last_good: %{db: nil, media: nil}}}}
      end

      test = self()

      destination_retention = fn _dir, config, _opts ->
        send(test, {:destination_dry_run, config.key})
        {:ok, %{plan: %{delete: [], keep: [], unowned: [], other_directory: []}}}
      end

      opts = [retention: retention, destination_retention: destination_retention]
      {0, decoded} = json(["prune"], opts)
      by_name = Map.new(decoded["destinations"], &{&1["name"], &1})

      assert Map.keys(by_name) |> Enum.sort() == ["Off", "On", "Outer"]
      keys!(by_name["On"], ~w(key name kind state reason_code reason would_delete kept error))

      # Only the destination whose pruning is on is planned (#3456).
      on_key = "dest:" <> on.id
      assert_received {:destination_dry_run, ^on_key}
      refute_received {:destination_dry_run, _}
      assert %{"would_delete" => [], "kept" => 0, "error" => nil} = by_name["On"]

      for name <- ["Off", "Outer"],
          do: assert(%{"would_delete" => nil, "kept" => nil} = by_name[name])

      assert %{"state" => "on", "key" => key} = by_name["On"]
      assert key == "dest:" <> on.id
      assert %{"state" => "off"} = by_name["Off"]
      assert by_name["Off"]["key"] == "dest:" <> off.id

      assert %{"state" => "blocked", "reason_code" => "destination_overlap"} = by_name["Outer"]
      assert by_name["Outer"]["key"] == "dest:" <> blocked.id

      {0, text} = main(["prune"], opts)
      assert text =~ "Outer (local): pruning blocked: it overlaps another backup destination"
      assert text =~ "nothing would be deleted there; 0 kept"
    end

    @tag :tmp_dir
    test "lists what each prunable destination would delete, and deletes nothing there " <>
           "(#3456)",
         %{dir: dir, tmp_dir: tmp_dir} do
      put_backups(local_destination_roots: [tmp_dir])
      site = Path.join(tmp_dir, "site")
      File.mkdir_p!(Path.join(site, "db"))
      admin = BackupSchedules.platform_admin()

      dest =
        Backups.create_backup_destination!(
          %{name: "NAS", kind: "local", settings: %{"path" => site}},
          actor: admin
        )

      key = "dest:" <> dest.id
      {:ok, dir_id} = KilnCMS.Backups.DirId.local(dir)
      old = System.os_time(:second) - 400 * 86_400

      # Three in-app backups this directory sent there: the two older ones
      # have aged out, the newest is kept.
      for stamp <- ["20200101-000000", "20200201-000000", "20200301-000000"] do
        {:ok, artifact} =
          Artifact.from_manifest(%{kind: "db", path: "db/kiln-db-#{stamp}.dump", verified: true})

        artifact =
          Map.update!(artifact, :destinations, &Map.put(&1, key, %{"status" => "ok"}))

        run =
          Backups.start_run!(
            %{
              stamp: stamp,
              trigger: "manual",
              started_at: ~U[2020-01-01 00:00:00Z],
              dir_id: dir_id
            },
            actor: Backups.system()
          )

        Backups.finish_run!(run, %{artifacts: [artifact]}, actor: Backups.system())

        for name <- ["kiln-db-#{stamp}.dump", Artifact.sidecar_name(:db, stamp)] do
          path = Path.join([site, "db", name])
          File.write!(path, "data #{stamp}")
          File.touch!(path, old)
        end
      end

      before = File.ls!(Path.join(site, "db")) |> Enum.sort()

      {0, decoded} = json(["prune"])

      assert [%{"name" => "NAS", "state" => "on", "error" => nil} = reported] =
               decoded["destinations"]

      stamps = reported["would_delete"] |> Enum.map(& &1["stamp"]) |> Enum.sort()
      assert stamps == ["20200101-000000", "20200201-000000"]
      keys!(hd(reported["would_delete"]), ~w(stamp kind sub files reason_code))
      assert reported["kept"] >= 1

      {0, text} = main(["prune"])
      assert text =~ "NAS (local): pruning on\n    would delete there (2;"

      # Nothing went on the destination, and no run was marked pruned there.
      assert File.ls!(Path.join(site, "db")) |> Enum.sort() == before

      for run <- Backups.list_runs!(actor: Backups.system()), artifact <- run.artifacts do
        assert get_in(artifact.destinations, [key, "status"]) == "ok"
      end
    end

    test "a destination whose dry run fails is its own error, and exits 1 (#3456)" do
      on = BackupDestinations.destination!(%{name: "Hung"})

      retention = fn _dir, _opts ->
        {:ok, %{plan: %{delete: [], keep: [], last_good: %{db: nil, media: nil}}}}
      end

      test = self()

      destination_retention = fn _dir, _config, opts ->
        send(test, {:opts, opts})
        {:error, {:list, "timed out"}}
      end

      opts = [
        retention: retention,
        destination_retention: destination_retention,
        list_call_ms: 1234
      ]

      {1, decoded} = json(["prune"], opts)
      assert_received {:opts, given}
      assert given[:dry_run] == true
      assert given[:list_call_ms] == 1234

      assert %{"code" => "destination_plan_failed", "message" => message} = decoded["error"]
      assert message =~ on.name

      assert [%{"would_delete" => nil, "error" => %{"code" => "list", "message" => why}}] =
               decoded["destinations"]

      assert why =~ "couldn't list the destination"

      {1, text} = main(["prune"], opts)
      assert text =~ "#{on.name} (fake): pruning on\n    couldn't plan: couldn't list"
    end

    defp no_local_prune(_dir, _opts),
      do: {:ok, %{plan: %{delete: [], keep: [], last_good: %{db: nil, media: nil}}}}

    defp kept_plan(kept),
      do: {:ok, %{plan: %{delete: [], keep: List.duplicate(%{}, kept), unowned: []}}}

    # `n` prunable destinations, and their keys in the order prune reports them.
    defp prunable!(n) do
      for i <- 1..n, do: "dest:" <> BackupDestinations.destination!(%{name: "D#{i}"}).id
    end

    test "destination dry runs run side by side (#3845)" do
      keys = prunable!(2)
      test = self()

      destination_retention = fn _dir, config, _opts ->
        send(test, {:started, config.key, self()})

        receive do
          :go -> kept_plan(1)
        end
      end

      opts = [retention: &no_local_prune/2, destination_retention: destination_retention]
      prune = Task.async(fn -> json(["prune"], opts) end)

      # One after another, the second would never start while the first waits.
      pids =
        for key <- keys do
          assert_receive {:started, ^key, pid}, 5_000
          pid
        end

      Enum.each(pids, &send(&1, :go))
      assert {0, decoded} = Task.await(prune)
      assert Enum.all?(decoded["destinations"], &(&1["kept"] == 1 and &1["error"] == nil))
    end

    test "one deadline bounds every destination dry run, and kills what is still going " <>
           "(#3845)" do
      prunable!(5)
      test = self()

      destination_retention = fn _dir, config, opts ->
        send(test, {:started, config.key, self(), opts[:deadline]})
        Process.sleep(:infinity)
      end

      opts = [
        retention: &no_local_prune/2,
        destination_retention: destination_retention,
        destination_plans_ms: 200
      ]

      started = System.monotonic_time(:millisecond)
      {1, decoded} = json(["prune"], opts)
      assert System.monotonic_time(:millisecond) - started < 5_000

      assert %{"code" => "destination_plan_failed"} = decoded["error"]
      assert length(decoded["destinations"]) == 5

      for entry <- decoded["destinations"] do
        assert %{"would_delete" => nil, "kept" => nil, "error" => error} = entry
        assert %{"code" => "timed_out", "message" => message} = error
        assert message =~ "200 ms"
      end

      # Four at a time: the fifth was due to start after the deadline, so it
      # never did. Each was given the deadline, and none is left running.
      assert_received {:started, _key, first, deadline}
      assert is_integer(deadline)

      pids =
        for _ <- 1..3, reduce: [first] do
          pids ->
            assert_received {:started, _key, pid, ^deadline}
            [pid | pids]
        end

      refute_received {:started, _key, _pid, _deadline}
      refute Enum.any?(pids, &Process.alive?/1)

      {1, text} = main(["prune"], opts)
      assert text =~ "couldn't plan: its dry run didn't finish within the report's time limit"
    end

    test "a destination dry run that crashes is that destination's error (#3845)" do
      prunable!(2)
      instant = fn _dir, _config, _opts -> kept_plan(0) end
      opts = [retention: &no_local_prune/2, destination_retention: instant]
      {0, decoded} = json(["prune"], opts)
      [crashes, fine] = Enum.map(decoded["destinations"], & &1["key"])

      destination_retention = fn _dir, config, _opts ->
        if config.key == crashes, do: raise("boom with a secret"), else: kept_plan(2)
      end

      opts = [retention: &no_local_prune/2, destination_retention: destination_retention]
      {1, decoded} = json(["prune"], opts)

      assert [
               %{"key" => ^crashes, "error" => %{"code" => "crashed", "message" => message}},
               %{"key" => ^fine, "error" => nil, "kept" => 2}
             ] = decoded["destinations"]

      refute message =~ "secret"
      assert %{"code" => "destination_plan_failed", "message" => why} = decoded["error"]
      [crashed_name, fine_name] = Enum.map(decoded["destinations"], & &1["name"])
      assert why =~ crashed_name
      refute why =~ fine_name
    end

    test "destinations keep their order, whichever dry run finishes first (#3845)" do
      prunable!(4)
      instant = fn _dir, _config, _opts -> kept_plan(0) end
      opts = [retention: &no_local_prune/2, destination_retention: instant]
      {0, decoded} = json(["prune"], opts)
      keys = Enum.map(decoded["destinations"], & &1["key"])
      rank = keys |> Enum.with_index() |> Map.new()

      # The first listed finishes last.
      destination_retention = fn _dir, config, _opts ->
        i = rank[config.key]
        Process.sleep((3 - i) * 60)
        kept_plan(i)
      end

      opts = [retention: &no_local_prune/2, destination_retention: destination_retention]
      {0, decoded} = json(["prune"], opts)

      assert Enum.map(decoded["destinations"], &{&1["key"], &1["kept"]}) ==
               Enum.map(keys, &{&1, rank[&1]})
    end

    test "two WebDAV folders nested on different hosts may be one server" do
      # Seeded: no request is made, and the create validation would contact
      # the servers to check them.
      for {name, url} <- [
            {"Nas", "https://nas.example.com/dav/kiln"},
            {"Alias", "https://10.0.0.5/dav/kiln/inner"}
          ] do
        Ash.Seed.seed!(KilnCMS.Backups.DestinationConfig, %{
          name: name,
          kind: "webdav",
          settings: %{"url" => url, "username" => "alice"},
          enabled: true
        })
      end

      retention = fn _dir, _opts ->
        {:ok, %{plan: %{delete: [], keep: [], last_good: %{db: nil, media: nil}}}}
      end

      {0, decoded} = json(["prune"], retention: retention)
      by_name = Map.new(decoded["destinations"], &{&1["name"], &1})

      for name <- ["Nas", "Alias"] do
        assert %{"state" => "blocked", "reason_code" => "destination_overlap_possible_webdav"} =
                 by_name[name]
      end
    end
  end

  describe "rescan" do
    defp rescanned(attrs) do
      Map.merge(
        %{
          scope: :local,
          local: %{
            summary: %{
              imported: 2,
              pending: 0,
              skipped: 0,
              failed: 0,
              deferred: 0,
              reevaluated: 1
            },
            error: nil
          },
          destinations: [],
          registered: [],
          not_recorded: [],
          counts: %{registered: 0, failed: 0}
        },
        attrs
      )
    end

    test "local only without the flag, with the importer's summary passed through" do
      test = self()

      rescan = fn actor, opts ->
        send(test, {:asked, actor, opts})
        {:ok, rescanned(%{})}
      end

      {0, text} = main(["rescan"], rescan: rescan)
      assert text =~ "2 imported"
      assert text =~ "1 reevaluated"
      assert_received {:asked, %KilnCMS.SystemActor{subsystem: :backups}, [destinations: false]}

      {0, decoded} = json(["rescan"], rescan: rescan)
      assert %{"scope" => "local", "summary" => %{"imported" => 2, "reevaluated" => 1}} = decoded
      refute Map.has_key?(decoded, "destinations")
    end

    test "a failed import exits 1" do
      local = %{summary: %{imported: 0, failed: 1}, error: nil}
      {1, decoded} = json(["rescan"], rescan: fn _, _ -> {:ok, rescanned(%{local: local})} end)
      assert decoded["error"]["code"] == "import_failed"
    end

    test "an importer error, or a refused rescan, exits 1" do
      local = %{summary: nil, error: ":eacces"}
      {1, decoded} = json(["rescan"], rescan: fn _, _ -> {:ok, rescanned(%{local: local})} end)
      assert %{"error" => %{"code" => "rescan_failed"}, "summary" => nil} = decoded

      {1, decoded} = json(["rescan"], rescan: fn _, _ -> {:error, :already_running} end)
      assert %{"error" => %{"code" => "rescan_failed", "message" => message}} = decoded
      assert message =~ "already running"
    end

    test "--destinations reports each destination, and exits 1 when one failed" do
      store = %{key: "dest:a", label: "Nas", kind: "local", state: :listed, sets: 2, error: nil}
      stamp = "20260101-000000"

      result =
        rescanned(%{
          scope: :destinations,
          destinations: [
            store,
            %{store | label: "Off", state: :failed, sets: 0, error: "refused"}
          ],
          registered: [%{stamp: stamp, components: [:db], bytes: 2048, destinations: ["Nas"]}],
          not_recorded: [
            %{
              stamp: "20260102-000000",
              reason: :conflicting,
              detail: "its copies differ",
              destinations: ["Nas"]
            }
          ]
        })

      rescan = fn _actor, destinations: true -> {:ok, result} end

      {1, text} = main(["rescan", "--destinations"], rescan: rescan)
      assert text =~ "Nas: 2 backup(s) there"
      assert text =~ "Off: failed: refused"
      assert text =~ "added #{stamp}  db  2.0 KiB  on Nas"
      assert text =~ "not added 20260102-000000  conflicting: its copies differ"

      {1, decoded} = json(["rescan", "--destinations"], rescan: rescan)
      assert decoded["error"]["code"] == "destination_failed"
      assert decoded["scope"] == "destinations"

      assert [%{"name" => "Nas", "state" => "listed"}, %{"error" => "refused"}] =
               decoded["destinations"]

      assert [%{"stamp" => ^stamp}] = decoded["registered"]
    end

    test "for real, against an empty directory, each records an event with no actor" do
      {0, decoded} = json(["rescan"])
      assert decoded["summary"]["failed"] == 0
      {0, decoded} = json(["rescan", "--destinations"])
      assert decoded["counts"]["registered"] == 0

      events = KilnCMS.Security.list_instance_events!(actor: BackupSchedules.platform_admin())
      assert [_, _] = events = Enum.filter(events, &(&1.type == :backup_rescanned))
      assert Enum.all?(events, &(is_nil(&1.actor_id) and &1.metadata["via"] == "release"))
    end

    test "a found backup is listed as imported in text, and as found in JSON" do
      {:ok, _run} =
        Backups.register_found_run(
          %{
            stamp: "20260101-000000",
            trigger: "rescan",
            status: :succeeded,
            components: [:db],
            started_at: ~U[2026-01-01 00:00:00Z],
            finished_at: ~U[2026-01-01 00:00:00Z],
            artifacts: [%{kind: :db, name: "kiln-db-20260101-000000.dump", bytes: 1}]
          },
          actor: Backups.system()
        )

      {0, text} = main(["list"])
      assert text =~ ~r/20260101-000000\s+succeeded\s+imported\s+db/
      {0, decoded} = json(["list"])
      assert [%{"origin" => "found"}] = decoded["runs"]
    end
  end
end
