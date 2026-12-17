defmodule KilnCMS.Backups.Restore.BoundaryTest do
  @moduledoc """
  The restore preflight is designed not to change anything (part of #2226).
  This checks the design. It doesn't prove that nothing can be changed.

  ## The call graph

  This follows every call from the command's entry points, and from every
  function in its own modules, through the compiled code of `KilnCMS` and
  `Kiln` modules, as `KilnCMS.Backups.Before.MigrateBoundaryTest` does. It
  stops at any other module, so here those are denied by default, Ecto and
  `File` included:

    * A call outside is a failure unless its module only computes
      (`@pure`), or that exact function is listed (`@allowed`).
    * One that could matter (a transaction, a process, a port, a setting) is
      allowed only from the functions listed for it (`@allowed_from`).
    * One whose arguments decide what it does must have exactly the literal
      arguments listed (`@literal`): for example, a file opened to read.
    * Every call of a function value is listed (`@dynamic`), with what it
      can be. A call to a module or function that isn't written out fails.
    * It stops at two Ash reads, `list_runs/1` and `backup_lock/1`, and a
      test checks that both are read actions. Both run inside
      `DatabaseFacts.read_only/2`, where Postgres refuses writes.

  In `CLI.run/3`, only the `:preflight` clause is followed.

  ## What it can't see

    * What a function value does. The listed ones are this code's own, or
      test seams whose defaults are followed where they're written out.
    * Inside the allowed modules, Ash's reads, the repo's start, and
      protocols. A read action's own hooks are Ash's. The read-only
      transaction, not this test, is what stops those from writing to the
      database. It doesn't stop files, jobs in another transaction or
      advisory locks.
    * What a command does. `pg_restore` and `df` are limited by
      `KilnCMS.Backups.Restore.Reader`, whose tests show that a command can't
      write to a file there. It could still create an empty one. This is a
      set of limits, not a sandbox.
    * A crash of the VM. `KilnCMS.Backups.Restore.CrashFilesTest` and
      `KilnCMS.Scripts.BackupOverlayTest` test crash and core files, and say
      what they can't cover.
    * SQL text. `KilnCMS.Backups.Restore.DatabaseFactsTest` checks that.
    * Code made by macros that isn't in the compiled code, NIFs, and what
      happens before the command starts: the VM and release boot, the
      runtime config and, for the Mix task, compiling the checkout.

  ## Before and after

  The last tests compare rows, catalog names, jobs, locks, audit events and
  files around real runs. They leave out Postgres's own statistics and file
  access times, which any read can change. They can't see a change that was
  undone.

  `async: false`: it changes the VM-wide backups env, and looks at every
  table and advisory lock in this suite's database.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.Test.RestoreFixtures

  alias KilnCMS.Backups
  alias KilnCMS.Backups.ArchiveHeader
  alias KilnCMS.Backups.CLI
  alias KilnCMS.Backups.Restore
  alias KilnCMS.Backups.Restore.{Migrations, Preflight, Report}
  alias KilnCMS.{Release, Repo}

  @own [
    Restore.Archive,
    Restore.Bounded,
    Restore.CrashFiles,
    Restore.DatabaseFacts,
    Restore.Decrypt,
    Restore.Key,
    Restore.LocalFacts,
    Restore.Migrations,
    Restore.Preflight,
    Restore.Reader,
    Restore.Report,
    Restore.Rules,
    Restore.Set,
    ArchiveHeader
  ]

  @entries [
    {Release, :backup, 1},
    {Release, :preflight, 3},
    {CLI, :main, 2},
    {CLI, :mix_preflight, 2},
    {Mix.Tasks.Kiln.Backup.Preflight, :run, 1}
  ]

  # Ash reads: not followed.
  @reads [{Backups, :list_runs, 1}, {Backups, :backup_lock, 1}]

  # Modules whose functions only compute. `Path` also lists files.
  @pure [
    Access,
    ArgumentError,
    Base,
    Calendar,
    DateTime,
    Enum,
    Exception,
    Float,
    Integer,
    Jason,
    Keyword,
    List,
    Map,
    MapSet,
    NaiveDateTime,
    OptionParser,
    Path,
    Plug.Crypto,
    Range,
    Regex,
    # Builds lazy streams; what they run is followed where it's written.
    Stream,
    String,
    String.Chars,
    :binary,
    :crypto,
    :elixir_erl_pass,
    :lists,
    :maps,
    :re
  ]

  @allowed [
    {Ash.Query, :deselect, 2},
    {Ash.Query, :do_filter, 2},
    {Ash.Query, :limit, 2},
    {Application, :app_dir, 2},
    {Application, :ensure_loaded, 1},
    {Application, :fetch_env!, 2},
    {Application, :get_env, 3},
    {Application, :started_applications, 0},
    {Ecto.UUID, :cast, 1},
    {File, :dir?, 1},
    {File, :ls, 1},
    {File, :lstat, 1},
    {File, :lstat, 2},
    {File, :read, 1},
    {File, :regular?, 1},
    {Kernel, :=~, 2},
    {Kernel, :inspect, 1},
    {Kernel, :put_in, 3},
    {Kernel, :struct!, 2},
    {Kernel.Utils, :raise, 1},
    {System, :find_executable, 1},
    {System, :get_env, 0},
    {System, :get_env, 1},
    {System, :monotonic_time, 1},
    {:file, :close, 1},
    {:file, :read, 2},
    # What this VM's crypto offers (`KilnCMS.Crypto.Capabilities`), read
    # before decrypting a backup (#3824).
    {:ssh, :default_algorithms, 0},
    {:ssl, :groups, 1},
    {:timer, :hours, 1},
    {:timer, :minutes, 1}
  ]

  # Built-ins that compute, compare or look at a value or this process.
  @erlang ~w(++ -- atom_to_binary binary_part binary_to_integer bit_size byte_size ceil demonitor
             element error hd integer_to_binary iolist_size iolist_to_binary is_atom is_binary
             is_bitstring is_boolean is_function is_integer is_list is_map is_map_key
             is_reference length list_to_bitstring make_ref map_get max min monitor raise self
             throw tuple_size unlink)a

  # What could matter, and the only functions that may call it.
  @allowed_from %{
    # Always read-only and rolled back (`DatabaseFacts.read_only/2`).
    {Repo, :transaction, 2} => [{Restore.DatabaseFacts, :transaction, 2}],
    {Repo, :rollback, 1} => [{Restore.DatabaseFacts, :transaction, 2}],
    {Repo, :query!, 3} => [{Restore.DatabaseFacts, :query!, 1}],
    # Starts the repo, and stops it again.
    {Ecto.Migrator, :with_repo, 2} => [
      {Release, :preflight, 3},
      {Release, :backup_with_repo, 3}
    ],
    # Settings of this VM alone, before the repo starts.
    {Application, :put_env, 3} => [
      {Release, :private_connection_errors, 0},
      {Release, :read_through_unless_serving, 1}
    ],
    # This VM's crash file, off.
    {System, :put_env, 2} => [{Restore.CrashFiles, :turn_off, 0}],
    # The log goes to standard error instead of standard output.
    {:logger, :get_handler_config, 1} => [{Release, :logger_to_stderr, 1}],
    # This VM logs nothing, before its repo starts.
    {:logger, :set_primary_config, 2} => [{Release, :quiet_logs, 0}],
    {:logger, :remove_handler, 1} => [{Release, :logger_to_stderr, 1}],
    {:logger, :add_handler, 3} => [{Release, :logger_to_stderr, 1}],
    # Put there by `Ash.Query.filter`, for a comparison with `nil`. The stamp
    # and the id were both checked, so neither can be.
    {IO, :warn, 1} => [{Restore.Preflight, :for_target, 2}],
    # The command's own output.
    {IO, :puts, 1} => [{Release, :run_backup, 3}],
    {IO, :write, 1} => [{Release, :finish_backup, 2}, {CLI, :mix_preflight, 2}],
    {:erlang, :exit, 1} => [
      {Release, :run_backup, 3},
      {Release, :finish_backup, 2},
      {CLI, :mix_preflight, 2}
    ],
    # The deadline's processes, which run only the work they're given.
    {:erlang, :spawn_monitor, 1} => [{Restore.Bounded, :run, 2}],
    {:erlang, :spawn, 1} => [{Restore.Bounded, :watch, 2}, {Restore.Reader, :guard, 3}],
    {:erlang, :send, 2} => [
      {Restore.Bounded, :run, 2},
      {Release, :preflight, 3},
      {Restore.Reader, :feed, 4}
    ],
    {Logger, :put_process_level, 2} => [{Restore.Bounded, :run, 2}, {Restore.Reader, :feed, 4}],
    {:erlang, :exit, 2} => [
      {Restore.Bounded, :stop, 2},
      {Restore.Bounded, :watch, 2},
      {Restore.Reader, :read_stdin, 4}
    ],
    # A decrypted dump's feeder (#3824): linked to the reader, killed when it
    # returns, and writing only to the reader's port.
    {:erlang, :spawn_link, 1} => [{Restore.Reader, :feed, 4}],
    {:erlang, :port_command, 2} => [{Restore.Reader, :send_chunk, 3}],
    # Its command's process group id, killed with `kill_group/1` (a `sh -c
    # 'kill …'` port, the next allowance) at a limit or the caller's death.
    {Port, :info, 2} => [{Restore.Reader, :os_pid, 1}],
    {Process, :get, 2} => [{Backups, :system, 0}, {Restore.Bounded, :run, 2}],
    {Process, :put, 2} => [{Restore.Bounded, :run, 2}],
    # `rpc` watches for a caller that left; preflight is refused there.
    {:erlang, :group_leader, 0} => [{Release, :backup_in_node, 2}],
    # `pg_restore` and `df`, with their limits. The second is `Verify`'s
    # default, `Command.cmd/4`, which preflight replaces: `PreflightTest`
    # checks that.
    {:erlang, :open_port, 2} => [
      {Restore.Reader, :read, 3},
      {Restore.Reader, :read_stdin, 4},
      {Restore.Reader, :kill_group, 1},
      {KilnCMS.ExternalCommand, :run, 4}
    ],
    {:erlang, :port_close, 1} => [
      {Restore.Reader, :close, 1},
      {KilnCMS.ExternalCommand, :close, 1}
    ]
  }

  # Calls whose arguments decide what they do: these and nothing else.
  @literal %{
    {:file, :open, 2} => [[:read, :raw, :binary]],
    {Mix.Task, :run, 1} => ["app.config"],
    {Application, :ensure_all_started, 1} => [:ssl]
  }

  # Calls of a function value, and what it is.
  @dynamic [
    # Test seams. Each default is written out there, so it's followed.
    {CLI, :preflight, 2},
    {CLI, :mix_preflight, 2},
    {Release, :attempt_with_repo, 2},
    {Release, :preflight, 3},
    {Release, :preflight_logger, 2},
    {Release, :backup_with_repo, 3},
    {Restore.CrashFiles, :turn_off, 1},
    {Restore.Preflight, :lookup, 2},
    {Restore.Preflight, :run, 2},
    {Backups.Verify, :not_in_progress, 2},
    {Backups.Verify, :pg_restore_list, 4},
    # The decryptor and the decrypted dump's lister (#3824). Their defaults,
    # `Crypt.decrypt/2` and `Verify.list_stdin/4`, are followed.
    {Restore.Decrypt, :authenticate, 3},
    {Restore.Decrypt, :plaintext, 3},
    {Backups.Verify, :stdin_list, 4},
    # The age header's unwrap function, `Crypt`'s own, and a comprehension in
    # ML-KEM's sampling that compiles to a function value.
    {Backups.Crypt.Format, :open_header, 2},
    {Backups.Crypt.MLKEM768, :sample_cbd, 1},
    # One of `Artifact`'s name parsers, from the same module.
    {Backups.Markers, :stamps, 2},
    # Work passed in by this code's own functions, whose bodies are followed.
    {Restore.Bounded, :guarded, 1},
    {Restore.DatabaseFacts, :transaction, 2}
  ]

  describe "the call graph" do
    test "reaches only calls that are listed" do
      roots = @entries ++ Enum.flat_map(@own, &functions/1)
      for root <- roots, do: assert(clauses(root) != nil, "no code for #{format(root)}")

      {seen, problems, dynamic} = walk(roots)

      assert problems == [],
             "not allowed:\n" <>
               (problems |> Enum.uniq() |> Enum.sort() |> Enum.map_join("\n", &elem(&1, 1)))

      assert Enum.sort(dynamic) == Enum.sort(@dynamic)

      # It went where the command goes.
      for mfa <- [
            {CLI, :preflight, 2},
            {Restore.Preflight, :check, 3},
            {Backups.Verify, :run, 2},
            {Backups.Checksum, :concat, 1},
            {Backups.Chain, :fetch_held_stamp, 0},
            {Backups.DirId, :current, 1},
            {Backups.DiskView, :read, 4},
            {Backups.Preflight, :parse_df, 1},
            {Restore.Reader, :read, 3}
          ],
          do: assert(mfa in seen, "never reached #{format(mfa)}")

      # And not where the other commands go.
      for mfa <- [
            {CLI, :prune, 1},
            {CLI, :rescan, 1},
            {Backups, :request, 2},
            {Backups.Preflight, :free_space, 1},
            {Backups.DirId, :local, 1},
            {Backups.DirId, :publish, 2},
            {CLI, :mix_start, 0},
            {KilnCMS.Storage.Local, :check_writable, 0}
          ],
          do: refute(mfa in seen, "reached #{format(mfa)}")
    end

    test "every allowance is used, so none is left over" do
      {_seen, _problems, _dynamic, used} =
        walk_all(@entries ++ Enum.flat_map(@own, &functions/1))

      for {callee, callers} <- @allowed_from do
        assert Enum.sort(Map.get(used, callee, [])) == Enum.sort(callers), format(callee)
      end
    end

    test "catches each kind of write" do
      for {root, forbidden} <- [
            {{Backups.DirId, :publish, 2}, "File."},
            {{Backups.WorkState, :write, 3}, "File."},
            {{Backups.Checksum, :write_sidecar, 3}, "File."},
            {{KilnCMS.Storage.Local, :check_writable, 0}, "File."},
            {{Backups.Before.Migrate, :backup_and_migrate, 5}, "Ecto.Migrator.migrations/1"},
            {{Backups.Before.Migrate, :run, 2}, "Ecto.Migrator.run/3"},
            {{Backups, :import_run, 2}, "Ash."},
            {{Backups.Chain, :waiting_for, 1}, "KilnCMS.Repo.one/1"},
            {{CLI, :mix_start, 0}, "Mix.Task.run/1"},
            {{Release, :rollback, 2}, "Ecto.Migrator.run/3"}
          ] do
        assert clauses(root) != nil, "no code for #{format(root)}"
        {_seen, problems, _dynamic} = walk([root])

        assert Enum.any?(problems, fn {_callee, text} -> text =~ forbidden end),
               "#{format(root)} should be caught calling #{forbidden}"
      end
    end

    test "the two reads it stops at are read actions, on the stored data layer" do
      for {interface, resource} <- [list_runs: Backups.Run, backup_lock: Backups.Lock] do
        %{action: action} = interface!(resource, interface)
        assert %{type: :read} = Ash.Resource.Info.action(resource, action)
      end
    end

    test "only this code's own functions call read_only/2" do
      callers =
        for module <- @own, mfa <- functions(module), called?(mfa, :read_only), do: mfa

      assert Enum.sort(callers) == [
               {Restore.DatabaseFacts, :fact, 2},
               {Restore.DatabaseFacts, :read_only, 1},
               {Restore.Preflight, :held, 2},
               {Restore.Preflight, :lookup, 2}
             ]
    end
  end

  # They run alone in CI (`mix test --only table_lock`): a rename or a real
  # lock on a shared table holds up every other test that reads it.
  test "every test that renames or locks a shared table is tagged :table_lock" do
    for path <- Path.wildcard("test/kiln_cms/backups/restore/*_test.exs") do
      for [tag, body] <-
            Regex.scan(~r/(@tag :table_lock\n\s*)?test "[^"]*".*?\n    end\n/s, File.read!(path),
              capture: :all
            )
            |> Enum.map(fn [whole | _] -> [whole =~ "@tag :table_lock", whole] end),
          body =~ ~r/ALTER TABLE [a-z_]+ RENAME|LOCK TABLE/ do
        assert tag, "#{path}: untagged:\n#{String.slice(body, 0, 120)}"
      end
    end
  end

  describe "before and after a run" do
    setup do
      KilnCMS.Test.RestoreFixtures.keep_env!()
      original = Application.get_env(:kiln_cms, Backups, [])
      dir = backup_dir!()
      Application.put_env(:kiln_cms, Backups, Keyword.put(original, :dir, dir))
      on_exit(fn -> Application.put_env(:kiln_cms, Backups, original) end)

      {:ok, release} = Migrations.release()
      %{dir: dir, stub: pg_restore!(backup_dir!(), copy: copy_output(Enum.sort(release)))}
    end

    test "everything compared is the same, for a good backup, a bad one or one with no run",
         ctx do
      imported!([dump!(ctx.dir), media!(ctx.dir, 2)])
      File.write!(Path.join([ctx.dir, "db", "kiln-#{stamp()}.keep"]), "kiln-keep:made-up")
      File.write!(Path.join(ctx.dir, "manifest.json"), "{}")
      dump!(ctx.dir, "PGDMP other", "20261119-031700")

      before = snapshot(ctx.dir)

      assert {:ok, report} = Preflight.run({:stamp, stamp()}, pg_restore: ctx.stub)
      assert Report.ok?(report)

      assert {:ok, report} = Preflight.run({:stamp, "20261119-031700"}, pg_restore: ctx.stub)
      assert Report.ok?(report)

      assert {:ok, _} =
               Preflight.run({:stamp, stamp()}, pg_restore: ctx.stub, database: :unavailable)

      assert {:error, :not_found} = Preflight.run({:stamp, "20261120-031700"}, [])
      assert {1, _} = CLI.main(["preflight", "20261120-031700", "--json"], mode: :eval)

      after_good = snapshot(ctx.dir)
      for {part, value} <- before, do: assert(after_good[part] == value, "#{part} changed")

      # A changed file, then one that's missing.
      path = Path.join([ctx.dir, "db", "kiln-db-#{stamp()}.dump"])
      File.write!(path, "damaged")
      before = snapshot(ctx.dir)
      assert {:ok, report} = Preflight.run({:stamp, stamp()}, pg_restore: ctx.stub)
      refute Report.ok?(report)
      assert snapshot(ctx.dir) == before

      File.rm!(path)
      before = snapshot(ctx.dir)
      assert {:ok, _} = Preflight.run({:stamp, stamp()}, pg_restore: ctx.stub)
      assert snapshot(ctx.dir) == before
    end

    test "a backup directory that doesn't exist isn't created", ctx do
      absent = Path.join(ctx.dir, "absent")
      assert {:error, :not_found} = Preflight.run({:stamp, stamp()}, dir: absent)
      refute File.exists?(absent)
      refute File.exists?(Path.join(ctx.dir, ".kiln-dir-id"))
    end

    @tag :table_lock
    test "with schema_migrations missing, it isn't created", ctx do
      dump!(ctx.dir)
      Repo.query!("ALTER TABLE schema_migrations RENAME TO schema_migrations_moved")
      before = snapshot(ctx.dir)

      assert {:ok, report} = Preflight.run({:stamp, stamp()}, pg_restore: ctx.stub)
      assert Report.ok?(report)
      assert report.facts.database.migrations == {:error, :table_missing}
      assert snapshot(ctx.dir) == before
    end

    test "the comparison sees each kind of change", ctx do
      dump!(ctx.dir)
      path = Path.join([ctx.dir, "db", "kiln-db-#{stamp()}.dump"])

      for {part, change} <- [
            rows: fn -> imported!([%{kind: :db, name: "kiln-db-#{stamp()}.dump"}]) end,
            rows: fn ->
              Repo.query!(
                "INSERT INTO oban_jobs (state, queue, worker, args) " <>
                  "VALUES ('available', 'made_up', 'MadeUp', '{}')"
              )
            end,
            catalog: fn -> Repo.query!("CREATE TABLE r226_seen (id int)") end,
            locks: fn -> Repo.query!("SELECT pg_advisory_xact_lock(226226)") end,
            files: fn -> File.write!(path, "other") end,
            files: fn -> File.chmod!(path, 0o640) end,
            files: fn -> File.touch!(path, 1_000_000_000) end,
            files: fn -> File.write!(Path.join(ctx.dir, "new"), "") end
          ] do
        before = snapshot(ctx.dir)
        change.()
        assert snapshot(ctx.dir)[part] != before[part], "missed a change to #{part}"
      end
    end

    defp snapshot(dir) do
      tables =
        column("""
        SELECT c.oid::regclass::text FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p') ORDER BY 1
        """)

      # The jobs and audit events a run could add are among these.
      for table <- ~w(oban_jobs security_events), do: assert(table in tables)

      %{
        rows:
          Map.new(tables, fn table ->
            [hash] =
              column(
                "SELECT md5(coalesce(string_agg(t::text, E'\\n' ORDER BY t::text), '')) " <>
                  "FROM #{table} t"
              )

            {table, hash}
          end),
        catalog:
          column("""
          SELECT 'class ' || oid::regclass::text || relkind::text FROM pg_class
          WHERE relnamespace = 'public'::regnamespace
          UNION ALL SELECT 'proc ' || oid::regprocedure::text FROM pg_proc
          WHERE pronamespace = 'public'::regnamespace
          UNION ALL SELECT 'schema ' || nspname::text FROM pg_namespace
          WHERE nspname !~ '^pg_'
          UNION ALL SELECT 'extension ' || extname::text || extversion FROM pg_extension
          UNION ALL SELECT 'database ' || datname::text || datconnlimit::text ||
            coalesce(shobj_description(oid, 'pg_database'), '') FROM pg_database
          WHERE datname = current_database()
          ORDER BY 1
          """),
        locks:
          column("""
          SELECT concat_ws(' ', classid, objid, objsubid, mode, pid) FROM pg_locks
          WHERE locktype = 'advisory'
            AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
          ORDER BY 1
          """),
        files:
          for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true), into: %{} do
            stat = File.lstat!(path, time: :posix)
            data = if stat.type == :regular, do: sha(File.read!(path))
            {path, {data, Map.take(stat, [:type, :mode, :size, :inode, :mtime, :ctime])}}
          end
      }
    end

    defp column(sql), do: sql |> Repo.query!() |> Map.fetch!(:rows) |> List.flatten()
  end

  ## Walking

  defp walk(roots) do
    {seen, problems, dynamic, _used} = walk_all(roots)
    {seen, problems, dynamic}
  end

  defp walk_all(roots), do: walk(roots, MapSet.new(), [], [], %{})

  defp walk([], seen, problems, dynamic, used), do: {seen, problems, dynamic, used}

  defp walk([mfa | rest], seen, problems, dynamic, used) do
    if MapSet.member?(seen, mfa) do
      walk(rest, seen, problems, dynamic, used)
    else
      code = clauses(mfa)
      found = collect(code, elem(mfa, 0), [])
      calls = for {:call, callee, args} <- found, do: {callee, args}
      {own, outside} = Enum.split_with(calls, fn {callee, _args} -> follow?(callee) end)

      problems =
        Enum.flat_map(outside, &problem(mfa, &1)) ++
          for(
            :unwritten <- found,
            do: {mfa, "#{format(mfa)} calls a name that isn't written out"}
          ) ++
          problems

      written = written_functions(code)
      values = for {:function_value, fun} <- found, fun not in written, do: fun
      dynamic = if values == [], do: dynamic, else: [mfa | dynamic]

      used =
        for {callee, _args} <- Enum.uniq(outside), reduce: used do
          used -> Map.update(used, callee, [mfa], &Enum.uniq([mfa | &1]))
        end

      next = for {callee, _args} <- own, do: callee
      walk(next ++ rest, MapSet.put(seen, mfa), problems, dynamic, used)
    end
  end

  defp follow?({module, _name, _arity} = callee),
    do: ours?(module) and module != Repo and callee not in @reads and clauses(callee) != nil

  # An empty list when the call is allowed.
  defp problem(caller, {callee, args}) do
    if allowed?(caller, callee, args),
      do: [],
      else: [{callee, "#{format(caller)} -> #{format(callee)} #{inspect(literals(args))}"}]
  end

  defp allowed?(_caller, callee, _args) when callee in @reads or callee in @allowed, do: true

  defp allowed?(_caller, callee, args) when is_map_key(@literal, callee),
    do: List.last(literals(args)) in Map.fetch!(@literal, callee)

  defp allowed?(caller, callee, _args) when is_map_key(@allowed_from, callee),
    do: caller in Map.fetch!(@allowed_from, callee)

  defp allowed?(_caller, {:erlang, name, _arity}, _args), do: name in @erlang
  defp allowed?(_caller, {module, _name, _arity}, _args), do: module in @pure

  # Literal arguments as terms. `:unwritten` for any that isn't one, so it
  # never matches. A capture has no arguments to check, so it's refused.
  defp literals(nil), do: [:captured]

  defp literals(args) do
    Enum.map(args, fn arg ->
      try do
        :erl_parse.normalise(arg)
      rescue
        _not_a_literal -> :unwritten
      catch
        _kind, _not_a_literal -> :unwritten
      end
    end)
  end

  defp collect({:call, _, {:remote, _, {:atom, _, m}, {:atom, _, f}}, args}, self, acc),
    do: collect(args, self, [{:call, {m, f, length(args)}, args} | acc])

  defp collect({:call, _, {:remote, _, module, name}, args}, self, acc),
    do: collect([module, name, args], self, [:unwritten | acc])

  defp collect({:call, _, {:atom, _, f}, args}, self, acc),
    do: collect(args, self, [{:call, {self, f, length(args)}, args} | acc])

  # A function called where it's written is code like any other.
  defp collect({:call, _, {:fun, _, {:clauses, _}} = fun, args}, self, acc),
    do: collect([fun, args], self, acc)

  defp collect({:call, _, {:var, _, name} = fun, args}, self, acc),
    do: collect([fun, args], self, [{:function_value, name} | acc])

  defp collect({:call, _, fun, args}, self, acc),
    do: collect([fun, args], self, [{:function_value, :expression} | acc])

  defp collect(
         {:fun, _, {:function, {:atom, _, m}, {:atom, _, f}, {:integer, _, a}}},
         _self,
         acc
       ),
       do: [{:call, {m, f, a}, nil} | acc]

  defp collect({:fun, _, {:function, _m, _f, _a}}, _self, acc), do: [:unwritten | acc]

  defp collect({:fun, _, {:function, f, a}}, self, acc) when is_atom(f),
    do: [{:call, {self, f, a}, nil} | acc]

  defp collect(tuple, self, acc) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> collect(self, acc)

  defp collect(list, self, acc) when is_list(list),
    do: Enum.reduce(list, acc, &collect(&1, self, &2))

  defp collect(_leaf, _self, acc), do: acc

  # `with ... else` compiles to `_1 = fun ... end`, then a call of `_1`. These
  # are the compiler's own variables (one of ours has a name) that were given
  # a function written out in this code, whose body is followed.
  defp written_functions({:match, _, {:var, _, name}, {:fun, _, {:clauses, _}} = fun}) do
    own = written_functions(Tuple.to_list(fun))
    if Atom.to_string(name) =~ ~r/\A_\d+\z/, do: [name | own], else: own
  end

  defp written_functions(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> written_functions()

  defp written_functions(list) when is_list(list),
    do: Enum.flat_map(list, &written_functions/1)

  defp written_functions(_leaf), do: []

  defp called?(mfa, name) do
    found = mfa |> clauses() |> collect(elem(mfa, 0), [])
    Enum.any?(found, &match?({:call, {Restore.DatabaseFacts, ^name, _}, _}, &1))
  end

  defp interface!(resource, name) do
    reference =
      Backups
      |> Ash.Domain.Info.resource_references()
      |> Enum.find(&(&1.resource == resource))

    Enum.find(reference.definitions, &(&1.name == name))
  end

  defp ours?(module) do
    name = inspect(module)

    name == "KilnCMS" or String.starts_with?(name, "KilnCMS.") or
      String.starts_with?(name, "Kiln.")
  end

  defp functions(module) do
    for {:function, _, name, arity, _} <- forms(module),
        name not in [:__info__, :__struct__],
        do: {module, name, arity}
  end

  # Only what `bin/backup preflight` runs of the command dispatcher.
  defp clauses({CLI, :run, 3}) do
    for {:clause, _, [{:atom, _, :preflight} | _], _, _} = clause <- code({CLI, :run, 3}),
        do: clause
  end

  defp clauses(mfa), do: code(mfa)

  defp code({module, name, arity}) do
    Enum.find_value(forms(module), fn
      {:function, _, ^name, ^arity, clauses} -> clauses
      _other -> nil
    end)
  end

  defp forms(module) do
    key = {__MODULE__, module}

    case Process.get(key) do
      nil ->
        forms =
          with {_module, beam, _path} <- :code.get_object_code(module),
               {:ok, {_, [abstract_code: {:raw_abstract_v1, forms}]}} <-
                 :beam_lib.chunks(beam, [:abstract_code]) do
            forms
          else
            _no_code -> []
          end

        Process.put(key, forms)
        forms

      forms ->
        forms
    end
  end

  defp format({module, name, arity}), do: "#{inspect(module)}.#{name}/#{arity}"
end
