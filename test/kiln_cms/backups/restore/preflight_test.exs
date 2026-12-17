defmodule KilnCMS.Backups.Restore.PreflightTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.Preflight` and its `Report` (part of #2226): one
  backup checked end to end, with and without a run, a readable table or a
  database; that only the `:backups` system actor's read is used; and that no
  row, path or secret reaches the result or the log.

  `pg_restore` is a stand-in script. The run and lock reads are the real
  ones, through this suite's sandbox.

  `async: false`: it changes the VM-wide backups and storage env, renames
  tables inside the sandbox, and captures the log.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.Test.RestoreFixtures

  require Logger

  alias KilnCMS.Accounts.{OrgMembership, User}
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, CLI, DirId}
  alias KilnCMS.Backups.Restore.{Migrations, Preflight, Report}
  alias KilnCMS.Repo
  alias KilnCMS.Test.Eventually

  setup do
    KilnCMS.Test.RestoreFixtures.keep_env!()

    for key <- [KilnCMS.Backups, KilnCMS.Storage] do
      value = Application.get_env(:kiln_cms, key)

      on_exit(fn ->
        if value,
          do: Application.put_env(:kiln_cms, key, value),
          else: Application.delete_env(:kiln_cms, key)
      end)
    end

    dir = backup_dir!()
    %{dir: dir, stubs: backup_dir!()}
  end

  # A dump whose migrations are this release's own, unless `:copy` says
  # otherwise.
  defp preflight(ctx, opts \\ []) do
    {stub, opts} = Keyword.split(opts, [:copy, :copy_status, :list, :list_status, :version])
    {:ok, release} = Migrations.release()
    stub = Keyword.put_new(stub, :copy, copy_output(Enum.sort(release)))

    opts =
      Keyword.merge(
        [dir: ctx.dir, pg_restore: pg_restore!(ctx.stubs, stub)],
        opts
      )

    {target, opts} = Keyword.pop(opts, :target, {:stamp, stamp()})
    Preflight.run(target, opts)
  end

  defp report!(ctx, opts \\ []) do
    assert {:ok, report} = preflight(ctx, opts)
    report
  end

  defp codes(report, section, result),
    do: for(c <- report.checks, c.section == section, c.result == result, uniq: true, do: c.code)

  defp code!(report, section, id) do
    assert [%{code: code}] = Enum.filter(report.checks, &(&1.section == section and &1.id == id))
    code
  end

  describe "a good backup" do
    test "with a run: nothing blocks it, and the other sections say their own", ctx do
      run = imported!([dump!(ctx.dir), media!(ctx.dir, 2)])
      report = report!(ctx)

      assert Report.ok?(report)
      assert report.checks_finished
      assert report.backup.result == :no_blockers_found
      assert report.runbook.result == :incomplete
      assert report.in_app.result == :blocked
      refute report.in_app_restore_available
      assert report.components == [:db, :media]
      assert report.set.source == :run
      assert report.set.evidence == %{db: :run, media: :run}
      assert report.set.run.id == run.id
      assert report.unknown_count == Enum.count(report.checks, &(not &1.known))
      assert report.unknown_count > 0
      assert code!(report, :runbook, :secret_key) == :not_checked
      assert code!(report, :in_app, :availability) == :in_app_unavailable
      refute Map.has_key?(report, :ready)
    end

    test "made by the app, whatever its run says about being verified", ctx do
      artifact = dump!(ctx.dir)

      for verified <- [true, false] do
        %{stamp: stamp(), trigger: "test"}
        |> Backups.start_run!(actor: Backups.system())
        |> Backups.finish_run!(
          %{components: [:db], artifacts: [%{artifact | verified: verified}]},
          actor: Backups.system()
        )

        report = report!(ctx)
        assert Report.ok?(report)
        assert %{origin: :app, recorded_verified: %{db: ^verified}} = report.set.run
        Repo.query!("DELETE FROM backup_runs WHERE stamp = $1", [stamp()])
      end
    end

    test "by its run's id", ctx do
      run = imported!([dump!(ctx.dir)])
      assert Report.ok?(report!(ctx, target: {:id, run.id}))
    end

    test "a pre-migrate set with no run works from its sidecars", ctx do
      dump!(ctx.dir)
      File.write!(Path.join([ctx.dir, "db", Artifact.keep_name(stamp())]), "kiln-keep:made-up")

      report = report!(ctx)
      assert Report.ok?(report)
      assert report.set == %{stamp: stamp(), source: :files, evidence: %{db: :sidecar}, run: nil}
      assert code!(report, :backup, :run_record) == :not_recorded
    end
  end

  describe "recorded_verified" do
    test "app, imported and manifest-only sets: neither trusted nor required", ctx do
      artifact = dump!(ctx.dir)

      for verified <- [true, false] do
        run = imported!([%{artifact | verified: verified}])
        report = report!(ctx)
        assert Report.ok?(report)
        assert report.set.run.recorded_verified == %{db: verified}

        # A stored `true` doesn't hide a changed file.
        path = Path.join([ctx.dir, "db", artifact.name])
        original = File.read!(path)
        File.write!(path, "PGDMP changed dump")
        changed = report!(ctx)
        refute Report.ok?(changed)
        assert :checksum_changed in codes(changed, :backup, :block)
        File.write!(path, original)

        Repo.query!("DELETE FROM backup_runs WHERE stamp = $1", [run.stamp])
      end

      # A manifest that vouches for a file with no sidecar proves nothing.
      File.rm!(Path.join([ctx.dir, "db", Artifact.sidecar_name(:db, stamp())]))

      File.write!(
        Path.join(ctx.dir, "manifest.json"),
        Jason.encode!(%{
          artifacts: [
            %{kind: "db", path: "db/" <> artifact.name, sha256: artifact.sha256, verified: true}
          ]
        })
      )

      assert :sidecar_missing in codes(report!(ctx), :backup, :block)
    end
  end

  describe "without a readable database" do
    test "none at all: the files are checked, the facts are unknown, and it isn't ok", ctx do
      dump!(ctx.dir)
      test = self()

      report =
        report!(ctx,
          database: :unavailable,
          read_runs: fn _opts -> send(test, :read) end,
          held_stamp: fn -> send(test, :read) end
        )

      refute_received :read
      refute Report.ok?(report)
      refute report.checks_finished
      assert report.backup.result == :incomplete
      assert code!(report, :backup, :run_record) == :run_not_read
      assert code!(report, :backup, :in_progress) == :lock_not_read
      assert code!(report, :backup, :sha256) == :checksum_matches
      assert code!(report, :backup, :archive_migrations) == :migrations_read
      assert Enum.all?(Map.values(report.facts.database), &(&1 == {:error, :unreachable}))
    end

    test "a damaged file is still found", ctx do
      %{name: name} = dump!(ctx.dir)
      File.write!(Path.join([ctx.dir, "db", name]), "damaged")
      report = report!(ctx, database: :unavailable)
      assert report.backup.result == :blocked
      assert :checksum_changed in codes(report, :backup, :block)
    end

    @tag :table_lock
    test "an unreadable backup_runs table: the files are checked, and it isn't ok", ctx do
      dump!(ctx.dir)
      Repo.query!("ALTER TABLE backup_runs RENAME TO backup_runs_moved")

      report = report!(ctx)
      refute Report.ok?(report)
      refute report.checks_finished
      assert code!(report, :backup, :run_record) == :run_not_read
      assert code!(report, :backup, :sha256) == :checksum_matches
      # The database itself answers.
      assert {:ok, _} = report.facts.database.server
    end

    test "repo settings that can't be loaded don't stop the file checks", ctx do
      dump!(ctx.dir)
      config = Application.get_env(:kiln_cms, Repo)
      on_exit(fn -> Application.put_env(:kiln_cms, Repo, config) end)
      Application.put_env(:kiln_cms, Repo, Keyword.put(config, :vector_scan, :not_a_setting))
      assert %{__exception__: true} = catch_error(Repo.config())

      report = report!(ctx, database: :unavailable)
      assert code!(report, :backup, :sha256) == :checksum_matches
      assert [%{result: :ok}] = Enum.filter(report.checks, &(&1.id == :migrations_newer))
    end

    test "a run's id can't be looked up, and nothing is guessed", ctx do
      dump!(ctx.dir)

      assert preflight(ctx, target: {:id, Ash.UUID.generate()}, database: :unavailable) ==
               {:error, :id_needs_database}
    end

    test "an unreadable lock leaves a good set incomplete", ctx do
      imported!([dump!(ctx.dir)])
      report = report!(ctx, held_stamp: fn -> {:error, :boom} end)
      refute Report.ok?(report)
      assert report.backup.result == :incomplete
      assert code!(report, :backup, :in_progress) == :lock_not_read
    end
  end

  describe "who reads the run" do
    defp user(role) do
      Ash.Seed.seed!(User, %{
        email: "preflight-#{role}-#{System.unique_integer([:positive])}@example.com",
        hashed_password: "not-a-hash",
        confirmed_at: DateTime.utc_now(),
        role: role
      })
    end

    defp org_admin do
      viewer = user(:viewer)

      Ash.Seed.seed!(OrgMembership, %{
        organization_id: KilnCMS.Accounts.default_org_id(),
        user_id: viewer.id,
        role: :admin
      })

      viewer
    end

    test "the :backups system actor, refused as an error and never as not found", ctx do
      test = self()
      imported!([dump!(ctx.dir)])

      reader = fn opts ->
        send(test, {:read_as, opts[:actor], opts[:authorize_with]})
        Backups.list_runs(opts)
      end

      assert {:ok, _} = preflight(ctx, read_runs: reader)
      assert_received {:read_as, %KilnCMS.SystemActor{subsystem: :backups}, :error}
    end

    test "every other actor is refused, and the files never stand in for the run", ctx do
      run = imported!([dump!(ctx.dir)])

      actors = [
        nil,
        user(:viewer),
        user(:editor),
        org_admin(),
        KilnCMS.SystemActor.new(:links)
      ]

      for actor <- actors, target <- [{:stamp, stamp()}, {:id, run.id}] do
        result = Backups.with_actor(actor, fn -> preflight(ctx, target: target) end)
        assert result == {:error, :read_refused}, inspect(actor)
      end
    end

    # `CLI` refuses it under `rpc` (`CLITest`, `KilnCMS.ReleaseBackupTest`).
    test "only the command line names it, so no page, API or job can start it" do
      named =
        for path <- Path.wildcard("{lib,projects}/**/*.ex"),
            # A name in backticks is documentation.
            code = path |> File.read!() |> String.replace(~r/`[^`\n]*`/, ""),
            code =~ ~r/\bRestore\.(Preflight|\{[^}]*\bPreflight\b)/,
            do: path

      # The second is its own `defmodule`.
      assert Enum.sort(named) ==
               ["lib/kiln_cms/backups/cli.ex", "lib/kiln_cms/backups/restore/preflight.ex"]
    end
  end

  describe "what it runs" do
    test "only what the limited reader starts: the existing runner is never called", ctx do
      imported!([dump!(ctx.dir), media!(ctx.dir, 2)])

      session = :trace.session_create(:kiln_restore_preflight_test, self(), [])
      on_exit(fn -> :trace.session_destroy(session) end)

      for module <- [KilnCMS.ExternalCommand, KilnCMS.Backups.Command],
          do: :trace.function(session, {module, :_, :_}, true, [:local])

      :trace.function(session, {KilnCMS.Backups.Restore.Reader, :read, 3}, true, [:local])
      :trace.process(session, self(), true, [:call, :set_on_spawn])

      assert Report.ok?(report!(ctx))

      # `--version`, both listings, the versions and `df`.
      args =
        for _run <- 1..5 do
          assert_receive {:trace, _pid, :call, {module, :read, [exe, args, _limits]}}
          assert module == KilnCMS.Backups.Restore.Reader
          {Path.basename(exe), hd(args)}
        end

      assert Enum.sort(args) == [
               {"df", "-Pk"},
               {"pg_restore", "--data-only"},
               {"pg_restore", "--list"},
               {"pg_restore", "--list"},
               {"pg_restore", "--version"}
             ]

      refute_received {:trace, _pid, :call, _mfa}
    end
  end

  describe "this VM's crash file" do
    test "is off before the run, the lock or the archive is read", ctx do
      var = "ERL_CRASH_DUMP_SECONDS"
      before = System.get_env(var)

      on_exit(fn ->
        if before, do: System.put_env(var, before), else: System.delete_env(var)
      end)

      System.delete_env(var)
      imported!([dump!(ctx.dir)])
      test = self()

      report =
        report!(ctx,
          read_runs: fn opts ->
            send(test, {:run, System.get_env(var)})
            Backups.list_runs(opts)
          end,
          held_stamp: fn ->
            send(test, {:lock, System.get_env(var)})
            {:ok, nil}
          end
        )

      assert Report.ok?(report)
      assert_received {:run, "0"}
      assert_received {:lock, "0"}
    end
  end

  describe "a run and files that disagree" do
    test "block, and the files never replace the run", ctx do
      dump!(ctx.dir)
      imported!([media!(ctx.dir)])
      report = report!(ctx)
      assert report.set.source == :run
      assert :run_and_files_disagree in codes(report, :backup, :block)
      refute Report.ok?(report)
    end

    test "a digest the run recorded wins over a matching sidecar", ctx do
      artifact = dump!(ctx.dir)
      imported!([%{artifact | sha256: sha("something else")}])
      report = report!(ctx)
      assert :checksum_changed in codes(report, :backup, :block)
      refute Report.ok?(report)
    end
  end

  describe "a failed run" do
    test "with a whole, verified component says so; only in-app use is blocked by it", ctx do
      imported!([dump!(ctx.dir)], %{status: :failed, error: "ERRORMARK tar exited 2"})
      report = report!(ctx)
      assert Report.ok?(report)
      assert :run_failed_component_verified in codes(report, :backup, :warn)
      assert :run_not_succeeded in codes(report, :in_app, :block)
      refute inspect(report) =~ "ERRORMARK"
    end

    test "with a damaged component doesn't say it verified", ctx do
      %{name: name} = artifact = dump!(ctx.dir)
      imported!([artifact], %{status: :failed})
      File.write!(Path.join([ctx.dir, "db", name]), "damaged")
      report = report!(ctx)
      assert codes(report, :backup, :warn) == [:run_failed]
      assert report.backup.result == :blocked
    end

    test "a verified dump whose listing pg_restore couldn't make isn't called verified", ctx do
      imported!([dump!(ctx.dir)], %{status: :failed})
      report = report!(ctx, list: "x", list_status: 1)
      assert codes(report, :backup, :warn) == [:run_failed]
    end
  end

  describe "components" do
    test "by default, what the set has; a missing one asked for blocks", ctx do
      imported!([dump!(ctx.dir)])
      assert Report.ok?(report!(ctx))

      report = report!(ctx, components: [:db, :media])
      refute Report.ok?(report)
      assert :component_missing in codes(report, :backup, :block)
      # The one it has is still checked.
      assert code!(report, :backup, :sha256) == :checksum_matches
    end

    test "a database-only check doesn't depend on media, damaged or on S3", ctx do
      imported!([dump!(ctx.dir), media!(ctx.dir, 2)])
      File.rm!(Path.join([ctx.dir, "media", Artifact.part_name(stamp(), 1)]))
      Application.put_env(:kiln_cms, KilnCMS.Storage, adapter: KilnCMS.Storage.S3)

      report = report!(ctx, components: [:db])
      assert Report.ok?(report)
      refute Enum.any?(report.checks, &(&1.component == :media))
      assert report.facts.media == %{storage: :s3, layout: :not_local}

      refute Report.ok?(report!(ctx))
    end

    test "a media-only backup needs no pg_restore, and S3 doesn't make it bad", ctx do
      imported!([media!(ctx.dir, 2)])
      Application.put_env(:kiln_cms, KilnCMS.Storage, adapter: KilnCMS.Storage.S3)
      report = report!(ctx, pg_restore: "definitely-not-installed-pg_restore")
      assert Report.ok?(report)
      refute Enum.any?(report.checks, &(&1.component == :db))
    end
  end

  describe "sections stay apart" do
    test "newer and unknown migrations block in-app use and leave the backup good", ctx do
      dump!(ctx.dir)
      {:ok, release} = Migrations.release()
      report = report!(ctx, copy: copy_output([5, 99_990_101_000_000 | Enum.sort(release)]))

      assert Report.ok?(report)
      assert report.backup.result == :no_blockers_found
      blocks = codes(report, :in_app, :block)
      assert :migrations_newer in blocks
      assert :migrations_unknown in blocks
    end

    test "a server, role or extension problem never changes the backup", ctx do
      dump!(ctx.dir)

      list =
        listing()
        |> String.replace(
          "Dumped from database version: 17.2",
          "Dumped from database version: 99.0"
        )
        |> String.replace("EXTENSION - citext", "EXTENSION - made_up_extension")

      report = report!(ctx, list: list)
      assert Report.ok?(report)
      assert :server_older in codes(report, :in_app, :block)
      assert :extension_missing in codes(report, :in_app, :block)
      assert codes(report, :runbook, :block) == []
    end

    test "no pg_restore blocks the runbook, and leaves the backup incomplete", ctx do
      dump!(ctx.dir)
      report = report!(ctx, pg_restore: "definitely-not-installed-pg_restore")
      refute Report.ok?(report)
      assert report.backup.result == :incomplete
      assert codes(report, :backup, :block) == []
      assert :pg_restore_missing in codes(report, :runbook, :block)
    end

    test "psql is never needed", ctx do
      dump!(ctx.dir)
      bin = Path.join(ctx.stubs, "bin")
      File.mkdir_p!(bin)

      for tool <- ~w(df tar shasum sha256sum sh cat),
          exe = System.find_executable(tool),
          do: File.ln_s!(exe, Path.join(bin, tool))

      stub = pg_restore!(ctx.stubs)
      path = System.get_env("PATH")
      on_exit(fn -> System.put_env("PATH", path) end)
      System.put_env("PATH", bin)
      assert System.find_executable("psql") == nil

      report = report!(ctx, pg_restore: stub)
      assert Report.ok?(report)
      assert codes(report, :runbook, :block) == []
      refute inspect(report.checks, limit: :infinity) =~ "psql"
    end

    test "an old pg_restore is never asked to read the archive", ctx do
      dump!(ctx.dir)
      report = report!(ctx, version: "pg_restore (PostgreSQL) 11.1")
      assert report.backup.result == :incomplete
      assert code!(report, :backup, :pg_restore) == :archive_not_listed
      assert code!(report, :backup, :archive_migrations) == :migrations_not_read
    end
  end

  describe "refusals" do
    test "a running run, and one the lock holds, aren't read", ctx do
      dump!(ctx.dir)
      Backups.start_run!(%{stamp: stamp(), trigger: "test"}, actor: Backups.system())
      report = report!(ctx)
      assert report.backup.result == :blocked
      assert :in_progress in codes(report, :backup, :block)
      refute Enum.any?(report.checks, &(&1.id == :sha256))

      Repo.query!("DELETE FROM backup_runs WHERE stamp = $1", [stamp()])
      report = report!(ctx, held_stamp: fn -> {:ok, stamp()} end)
      assert code!(report, :backup, :in_progress) == :in_progress
      refute Enum.any?(report.checks, &(&1.id == :sha256))
    end

    test "an encrypted component is refused and never listed", ctx do
      imported!([Map.put(dump!(ctx.dir), :encrypted?, true)])
      report = report!(ctx)
      assert :encrypted in codes(report, :backup, :block)
      refute Enum.any?(report.checks, &(&1.id == :pg_restore))
    end

    test "a .dump.age is refused as encrypted with no flag on its run (#3824)", ctx do
      {name, hex, bytes} = file = write!(ctx.dir, "db", "kiln-db-#{stamp()}.dump.age", "age")
      sidecar!(ctx.dir, :db, [file])
      imported!([%{kind: :db, name: name, bytes: bytes, sha256: hex, verified: true}])
      report = report!(ctx)
      assert :encrypted in codes(report, :backup, :block)
      refute Enum.any?(report.checks, &(&1.id == :pg_restore))
    end

    test "an encrypted component with no key names --identity-file", ctx do
      imported!([Map.put(dump!(ctx.dir), :encrypted?, true)])
      report = report!(ctx, decryptor: fn _, _ -> flunk("decrypted without a key") end)

      assert [%{detail: detail}] =
               Enum.filter(report.checks, &(&1.code == :encrypted and &1.result == :block))

      assert detail =~ "--identity-file"
      assert IO.iodata_to_binary(Report.text(report)) =~ "--identity-file"
    end

    test "a stamp nothing has, and an id with no run", ctx do
      assert preflight(ctx) == {:error, :not_found}
      assert preflight(ctx, target: {:id, Ash.UUID.generate()}) == {:error, :not_found}
      assert preflight(ctx, database: :unavailable) == {:error, :not_found_here}
    end

    test "a run recorded in another backup directory is said, not refused", ctx do
      {:ok, _here} = DirId.ensure_existing(ctx.dir)
      imported!([dump!(ctx.dir)])
      Repo.query!("UPDATE backup_runs SET dir_id = gen_random_uuid()")
      report = report!(ctx)
      assert Report.ok?(report)
      assert code!(report, :backup, :directory) == :other_directory
    end
  end

  describe "an encrypted backup with a key (#3824)" do
    alias KilnCMS.Backups.Crypt
    alias KilnCMS.Backups.Crypt.Bech32
    alias KilnCMS.Test.FakeAge

    setup ctx do
      crypt = Application.get_env(:kiln_cms, Crypt)

      on_exit(fn ->
        if crypt,
          do: Application.put_env(:kiln_cms, Crypt, crypt),
          else: Application.delete_env(:kiln_cms, Crypt)
      end)

      key =
        "age-secret-key-pq-" |> Bech32.encode(:crypto.strong_rand_bytes(32)) |> String.upcase()

      {:ok, identity} = Crypt.parse_identity(key)
      key_dir = backup_dir!()
      key_file = Path.join(key_dir, "key.txt")
      File.write!(key_file, "# a key file\n#{key}\n")

      {:ok, release} = Migrations.release()
      plaintext = "PGDMP " <> :crypto.strong_rand_bytes(150_000)
      File.write!(Path.join(key_dir, "plaintext"), plaintext)

      %{
        key: key,
        identity: identity,
        key_file: key_file,
        key_dir: key_dir,
        plaintext: plaintext,
        release: release,
        stdin_pg_restore: stdin_pg_restore!(ctx.stubs, key_dir, release)
      }
    end

    # A pg_restore that answers only for the plaintext on its standard input,
    # never for a path.
    defp stdin_pg_restore!(stubs, key_dir, release) do
      base = Path.join(stubs, "stdin_#{System.unique_integer([:positive])}")
      File.mkdir_p!(base)
      File.write!(Path.join(base, "list"), listing())
      File.write!(Path.join(base, "copy"), copy_output(Enum.sort(release)))
      path = Path.join(base, "pg_restore")

      File.write!(path, """
      #!/bin/sh
      [ "$1" = --version ] && { echo 'pg_restore (PostgreSQL) 17.12'; exit 0; }
      for arg; do case "$arg" in /*) exit 7 ;; esac; done
      cmp -s - '#{key_dir}/plaintext' || exit 8
      case "$1" in
        --list) cat '#{base}/list' ;;
        *) cat '#{base}/copy' ;;
      esac
      """)

      File.chmod!(path, 0o755)
      path
    end

    defp encrypted!(ctx, data, key_ids \\ []) do
      {name, hex, bytes} =
        file = write!(ctx.dir, "db", "kiln-db-#{stamp()}.dump.age", data)

      sidecar!(ctx.dir, :db, [file])

      imported!([
        %{
          kind: :db,
          name: name,
          bytes: bytes,
          sha256: hex,
          verified: true,
          encrypted?: true,
          key_ids: key_ids
        }
      ])
    end

    defp keyed(ctx, opts \\ []) do
      Preflight.run(
        {:stamp, stamp()},
        Keyword.merge(
          [
            dir: ctx.dir,
            pg_restore: ctx.stdin_pg_restore,
            identity_file: ctx.key_file,
            decryptor: FakeAge.decryptor()
          ],
          opts
        )
      )
    end

    defp written_files(dir) do
      for path <- Path.wildcard(Path.join(dir, "**/*"), match_dot: true),
          File.regular?(path),
          into: MapSet.new(),
          do: {path, File.stat!(path).size}
    end

    test "decrypts, lists and reads the migrations from standard input", ctx do
      encrypted!(ctx, FakeAge.encrypt(ctx.plaintext, ctx.identity), [Crypt.key_id(ctx.identity)])
      before = written_files(ctx.dir)

      assert {:ok, report} = keyed(ctx)
      assert Report.ok?(report), IO.iodata_to_binary(Report.text(report))
      refute :encrypted in codes(report, :backup, :block)
      assert code!(report, :backup, :decrypt) == :decrypted
      assert written_files(ctx.dir) == before
      refute IO.iodata_to_binary(Report.text(report)) =~ ctx.key
      refute inspect(report) =~ ctx.key
    end

    test "with the key BACKUP_ENCRYPTION_KEY configures, and no file", ctx do
      encrypted!(ctx, FakeAge.encrypt(ctx.plaintext, ctx.identity))

      Application.put_env(:kiln_cms, Crypt,
        mode: :key,
        key_id: Crypt.key_id(ctx.identity),
        key_source: {:file, %{"path" => ctx.key_file}}
      )

      assert {:ok, report} = keyed(ctx, identity_file: nil)
      assert Report.ok?(report), IO.iodata_to_binary(Report.text(report))

      # The key can't be read now: blocked, saying so.
      File.rm!(ctx.key_file)
      assert {:ok, report} = keyed(ctx, identity_file: nil)
      assert :key_unreadable in codes(report, :backup, :block)
    end

    test "the wrong key blocks and names the keys the backup needs", ctx do
      needed = "sha256:" <> String.duplicate("ab", 32)
      encrypted!(ctx, FakeAge.encrypt(ctx.plaintext, needed), [needed])

      assert {:ok, report} = keyed(ctx)
      assert [%{values: values}] = Enum.filter(report.checks, &(&1.code == :wrong_key))
      assert needed in values
      refute Report.ok?(report)
    end

    test "a damaged file blocks, and nothing is listed", ctx do
      file = FakeAge.encrypt(ctx.plaintext, ctx.identity)
      encrypted!(ctx, binary_part(file, 0, byte_size(file) - 30))

      assert {:ok, report} = keyed(ctx)
      assert :encrypted_damaged in codes(report, :backup, :block)
      refute Enum.any?(report.checks, &(&1.id == :pg_restore and &1.result == :ok))
    end

    test "a node without ML-KEM-768 blocks", ctx do
      encrypted!(ctx, FakeAge.encrypt(ctx.plaintext, ctx.identity))
      assert {:ok, report} = keyed(ctx, decryptor: FakeAge.decryptor(unavailable: true))
      assert :no_ml_kem in codes(report, :backup, :block)
    end

    test "a read from standard input gets more time the bigger the dump" do
      limits = [max_bytes: 1, max_lines: 1, timeout: 120_000]
      assert Preflight.stdin_limits(limits, 0) == limits
      assert Preflight.stdin_limits(limits, 4 * 1024 * 1024 - 1)[:timeout] == 120_000
      # 4 GiB of plaintext: at 4 MiB/s, 1024 more seconds.
      assert Preflight.stdin_limits(limits, 4 * 1024 * 1024 * 1024)[:timeout] == 1_144_000

      assert Keyword.delete(Preflight.stdin_limits(limits, 10 ** 12), :timeout) ==
               Keyword.delete(limits, :timeout)
    end

    test "a key file that can't be read, or isn't a key, ends the command", ctx do
      encrypted!(ctx, FakeAge.encrypt(ctx.plaintext, ctx.identity))
      marker = "KEYMARKER#{System.unique_integer([:positive])}"
      File.write!(ctx.key_file, marker <> "\n")

      log =
        capture_log(fn ->
          assert keyed(ctx) == {:error, :identity_file_invalid}

          assert keyed(ctx, identity_file: Path.join(ctx.key_dir, "absent")) ==
                   {:error, :identity_file_unreadable}
        end)

      refute log =~ marker
    end
  end

  describe "while it runs" do
    test "a file changed after it was hashed blocks", ctx do
      %{name: name} = dump!(ctx.dir)
      path = Path.join([ctx.dir, "db", name])
      File.write!(Path.join(ctx.stubs, "copy"), copy_output([1]))
      File.write!(Path.join(ctx.stubs, "list"), listing())

      # Runs while the archive is read. The preflight's own reader can't
      # write, so this waits for the test's write.
      File.write!(Path.join(ctx.stubs, "wait"), "")

      script =
        script!(ctx.stubs, "slow", """
        case "$1" in
          --version) echo 'pg_restore (PostgreSQL) 17.1' ;;
          --list) cat '#{ctx.stubs}/list' ;;
          *) while [ -e '#{ctx.stubs}/wait' ]; do sleep 0.05; done; cat '#{ctx.stubs}/copy' ;;
        esac
        """)

      task = Task.async(fn -> preflight(ctx, pg_restore: script) end)
      # The last archive read: the files were hashed and listed before it.
      Eventually.eventually(fn -> running?(script <> " --data-only") end, timeout_ms: 10_000)
      File.write!(path, File.read!(path) <> "more")
      File.rm!(Path.join(ctx.stubs, "wait"))

      assert {:ok, report} = Task.await(task, 30_000)
      assert code!(report, :backup, :sha256) == :checksum_matches
      assert code!(report, :backup, :file_changes) == :files_changed
      assert report.backup.result == :blocked
      refute Report.ok?(report)
    end

    test "a failed run's component that changed meanwhile isn't called verified", ctx do
      %{name: name} = artifact = dump!(ctx.dir)
      imported!([artifact], %{status: :failed})
      path = Path.join([ctx.dir, "db", name])
      File.write!(Path.join(ctx.stubs, "copy"), copy_output([1]))
      File.write!(Path.join(ctx.stubs, "list"), listing())
      File.write!(Path.join(ctx.stubs, "wait"), "")

      script =
        script!(ctx.stubs, "slow2", """
        case "$1" in
          --version) echo 'pg_restore (PostgreSQL) 17.1' ;;
          --list) cat '#{ctx.stubs}/list' ;;
          *) while [ -e '#{ctx.stubs}/wait' ]; do sleep 0.05; done; cat '#{ctx.stubs}/copy' ;;
        esac
        """)

      task = Task.async(fn -> preflight(ctx, pg_restore: script) end)
      Eventually.eventually(fn -> running?(script <> " --data-only") end, timeout_ms: 10_000)
      File.touch!(path, 1_000_000_000)
      File.rm!(Path.join(ctx.stubs, "wait"))

      assert {:ok, report} = Task.await(task, 30_000)
      assert code!(report, :backup, :file_changes) == :files_changed
      assert codes(report, :backup, :warn) == [:run_failed]
    end

    test "the whole command stops at its deadline, with no child left", ctx do
      dump!(ctx.dir)
      # Ends by itself, so without the deadline there'd be a report.
      script = hanging!(ctx, 6)
      started = System.monotonic_time(:millisecond)

      assert preflight(ctx, pg_restore: script, deadline: 2_000) == {:error, :deadline}
      assert System.monotonic_time(:millisecond) - started < 10_000
      Eventually.eventually(fn -> not running?(script) end, timeout_ms: 10_000)
    end

    test "a killed caller leaves no child", ctx do
      dump!(ctx.dir)
      script = hanging!(ctx)
      parent = self()

      caller =
        spawn(fn ->
          Process.put(:"$callers", [parent])
          preflight(ctx, pg_restore: script)
        end)

      Eventually.eventually(fn -> running?(script) end, timeout_ms: 10_000)
      Process.exit(caller, :kill)
      Eventually.eventually(fn -> not running?(script) end, timeout_ms: 10_000)
    end

    # One test each: killing the reader also drops the sandbox's connection.
    for seam <- [:read_runs, :held_stamp] do
      test "a killed caller leaves no process reading the database (#{seam})", ctx do
        dump!(ctx.dir)
        parent = self()

        block = fn ->
          send(parent, {:reading, self()})
          Process.sleep(:infinity)
        end

        fun = if unquote(seam) == :read_runs, do: fn _opts -> block.() end, else: block

        caller =
          spawn(fn ->
            Process.put(:"$callers", [parent])
            preflight(ctx, [{unquote(seam), fun}])
          end)

        assert_receive {:reading, reader}, 10_000
        ref = Process.monitor(reader)
        # Also waits for the monitor, as `BoundedTest` explains.
        assert Process.alive?(reader)
        Process.exit(caller, :kill)
        assert_receive {:DOWN, ^ref, :process, ^reader, :killed}, 5_000
      end
    end

    defp hanging!(ctx, seconds \\ 60) do
      script!(ctx.stubs, "hang#{System.unique_integer([:positive])}", """
      case "$1" in --version) echo 'pg_restore (PostgreSQL) 17.1'; exit 0 ;; esac
      sleep #{seconds}
      """)
    end

    defp running?(script) do
      {out, 0} = System.cmd("ps", ["-axo", "stat=,command="])

      out
      |> String.split("\n", trim: true)
      |> Enum.any?(&(String.contains?(&1, script) and not String.starts_with?(&1, "Z")))
    end
  end

  describe "what reaches the report" do
    test "no row, path, recorded error or secret, in the report, its text, its JSON or the log",
         ctx do
      marker = "ROWMARKER#{System.unique_integer([:positive])}"
      imported!([dump!(ctx.dir)], %{status: :failed, error: marker})
      marked = String.replace(copy_output([1, 2]), "2026-01-01 00:00:00", marker)

      log =
        capture_log(fn ->
          for opts <- [
                [copy: marked],
                [copy: marked, copy_status: 1],
                [list: marker, list_status: 1],
                [list: "; Dumped from database version: #{marker}\n"],
                [list: "1; 3079 1 EXTENSION - #{marker}\e[31m \n"],
                [read_runs: fn _opts -> raise marker end],
                [read_runs: fn _opts -> {:error, marker} end],
                [held_stamp: fn -> {:error, marker} end]
              ] do
            assert {:ok, report} = preflight(ctx, opts)
            json = report |> Report.data() |> Jason.encode!()
            text = report |> Report.text() |> IO.iodata_to_binary()

            for shown <- [
                  inspect(report, limit: :infinity, printable_limit: :infinity),
                  json,
                  text
                ] do
              refute shown =~ marker
              refute shown =~ ctx.dir
              refute shown =~ "postgres://"
              refute shown =~ Repo.config()[:password] <> "@"
            end
          end

          Logger.flush()
        end)

      refute log =~ marker
    end

    test "nothing is logged for the run and lock reads or the facts, at any level", ctx do
      imported!([dump!(ctx.dir)])
      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
      Logger.configure(level: :debug)

      log =
        capture_log([level: :debug], fn ->
          # The capture does see debug messages.
          Logger.debug("CONTROLMARK")
          Logger.flush()
        end)

      assert log =~ "CONTROLMARK"

      log =
        capture_log([level: :debug], fn ->
          assert Report.ok?(report!(ctx))
          Logger.flush()
        end)

      refute log =~ "SELECT"
      refute log =~ "backup_runs"
      refute log =~ "backup_locks"
    end

    test "no backup content can be in a raised error: an unexpected one is a code", ctx do
      dump!(ctx.dir)
      assert preflight(ctx, dir: :not_a_path) == {:error, :internal}
    end
  end

  describe "the wording" do
    # It's designed not to change anything. That isn't a promise that it
    # can't, so nothing may read like one.
    @promise ~r/
      can(no|')t\s+(change|write)\s | changes?\s+(nothing|anything)(?<!not\ to\ change\ anything) |
      without\s+[a-z\s]*changing | nothing\s+(is|was)\s+[a-z\s]*changed |
      sin\s+cambiar | sans\s+rien\s+modifier | no\s+cambia\b | ne\s+modifie\b
    /xi

    defp shown_text(report) do
      sources =
        Path.wildcard("lib/kiln_cms/backups/restore/*.ex") ++
          ["lib/mix/tasks/kiln.backup.preflight.ex", "rel/overlays/bin/backup"]

      # Of the shared files, the paragraphs and messages about preflight.
      shared =
        for path <-
              ["lib/kiln_cms/backups.ex", "lib/kiln_cms/backups/cli.ex"] ++
                ["lib/kiln_cms/release.ex", "lib/kiln_cms_web/live/backup_live.ex"] ++
                Path.wildcard("priv/gettext/{en,es,fr}/LC_MESSAGES/default.po"),
            block <- String.split(File.read!(path), "\n\n"),
            block =~ "preflight",
            do: {path, block}

      Enum.map(sources, &{&1, File.read!(&1)}) ++
        shared ++
        [
          {"help", CLI.usage()},
          {"mix help", CLI.usage(mode: :mix)},
          {"report", report |> Report.text() |> IO.iodata_to_binary()}
        ]
    end

    test "never promises that it can't change anything, in any language", ctx do
      imported!([dump!(ctx.dir)])

      for {where, text} <- shown_text(report!(ctx)) do
        text = String.replace(text, ~r/\s+#?\s*/, " ")

        assert Regex.run(@promise, text) == nil,
               "#{where}: #{inspect(Regex.run(@promise, text))}"
      end
    end

    test "says what it's designed to do, in the help, the report and the page", ctx do
      imported!([dump!(ctx.dir)])
      report = report!(ctx) |> Report.text() |> IO.iodata_to_binary()

      for text <- [report, CLI.usage(), CLI.usage(mode: :mix)] do
        assert String.replace(text, ~r/\s+/, " ") =~ "designed not to change anything"
      end

      for {locale, text} <- [
            en: "designed not to change anything",
            es: "diseñado para no cambiar nada",
            fr: "conçu pour ne rien modifier"
          ] do
        catalog = File.read!("priv/gettext/#{locale}/LC_MESSAGES/default.po")
        assert catalog =~ text
      end
    end

    test "the help and the Mix task's docs name every remaining risk" do
      {:docs_v1, _, _, _, %{"en" => mix_docs}, _, _} =
        Code.fetch_docs(Mix.Tasks.Kiln.Backup.Preflight)

      for text <- [Report.risks(), CLI.usage(), CLI.usage(mode: :mix), mix_docs] do
        text = String.replace(text, ~r/\s+/, " ")
        assert text =~ Report.risks()

        for risk <- [
              "empty file",
              "core file",
              "crash reporter",
              "mix kiln.backup.preflight doesn't turn off core files",
              "Turn off crash files, core files and crash reporters on the server",
              "access to the server"
            ],
            do: assert(text =~ risk, risk)
      end
    end

    test "the rule itself catches each promise, and allows what is said instead" do
      for text <- [
            "can't change anything",
            "it can't write to a file",
            "cannot change a row",
            "It restores and changes nothing",
            "changes anything",
            "without changing a thing",
            "Nothing is restored or changed",
            "sin cambiar nada",
            "sans rien modifier"
          ],
          do: assert(text =~ @promise, text)

      for text <- [
            "designed not to change anything",
            "diseñado para no cambiar nada",
            "conçu pour ne rien modifier"
          ],
          do: refute(text =~ @promise, text)
    end

    test "says files were checked only when a data file was read", ctx do
      said = "Files were still checked."
      text = fn report -> report |> Report.text() |> IO.iodata_to_binary() end

      %{name: name} = dump!(ctx.dir)
      path = Path.join([ctx.dir, "db", name])
      assert text.(report!(ctx, database: :unavailable)) =~ said

      # A finished report has nothing to add.
      refute text.(report!(ctx)) =~ said

      # Refused whole, refused by component, and a component it doesn't have.
      for {change, undo, opts} <- [
            {fn -> File.mkdir_p!(Path.join([ctx.dir, ".work", stamp()])) end,
             fn -> File.rm_rf!(Path.join(ctx.dir, ".work")) end, []},
            {fn -> File.write!(path <> ".partial", "x") end,
             fn -> File.rm!(path <> ".partial") end, []},
            {fn -> :ok end, fn -> :ok end, [components: [:media]]}
          ] do
        change.()
        report = report!(ctx, [database: :unavailable] ++ opts)
        undo.()
        refute report.checks_finished
        refute text.(report) =~ ~r/files? (was|were) (still )?checked/i
      end

      # A run whose file is missing: it was looked for, and never read.
      imported!([%{kind: :db, name: name, bytes: 1, sha256: sha("x")}])
      File.rm!(path)
      report = %{report!(ctx) | checks_finished: false}
      refute text.(report) =~ said
    end
  end

  describe "Report" do
    test "ok needs finished checks and a backup section with no blocker and nothing unknown" do
      for finished <- [true, false],
          backup <- [:blocked, :incomplete, :no_blockers_found],
          runbook <- [:blocked, :incomplete, :no_blockers_found],
          in_app <- [:blocked, :incomplete, :no_blockers_found] do
        report = %{
          checks_finished: finished,
          backup: %{result: backup},
          runbook: %{result: runbook},
          in_app: %{result: in_app}
        }

        assert Report.ok?(report) == (finished and backup == :no_blockers_found)
      end
    end

    test "the text shows unknown checks even when nothing blocks the backup", ctx do
      imported!([dump!(ctx.dir)])
      report = report!(ctx)
      text = report |> Report.text() |> IO.iodata_to_binary()

      assert text =~ "Backup: no blockers found"
      assert text =~ "In-app restore: not available"
      assert text =~ "#{report.unknown_count} unknown"
      assert text =~ "SECRET_KEY_BASE"
      assert text =~ Report.exit_meaning()
      assert text =~ "this backup directory"
      refute text =~ "this node"
      refute text =~ ~r/\b(safe|ready|compatible)\b/i

      data = report |> Report.data() |> Jason.encode!() |> Jason.decode!()
      assert data["unknown_count"] == report.unknown_count

      assert Enum.any?(data["checks"], &(&1["code"] == "not_checked" and &1["known"] == false))
      refute Map.has_key?(data, "ready")
    end

    test "control characters, line breaks and direction overrides are escaped" do
      for {raw, shown} <- [
            {"a\nb", "a\\nb"},
            {"a\r\tb", "a\\r\\tb"},
            {"\e[31mred", "\\e[31mred"},
            {"\0\d", "\\0\\d"},
            {"a\u{85}b", "a\\x{85}b"},
            {"a\u{202E}b", "a\\x{202E}b"},
            {"a\u{2028}b", "a\\x{2028}b"},
            {"é and 中", "é and 中"},
            {<<"a", 255>>, "a\\xFF"}
          ] do
        assert Report.escape(raw) == shown
      end
    end
  end
end
