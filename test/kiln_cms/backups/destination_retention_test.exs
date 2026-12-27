defmodule KilnCMS.Backups.DestinationRetentionTest do
  @moduledoc """
  Retention on an off-site destination (#2220, plan step S7, ADR 0064):
  `Retention.run_on_destination/3` against the test-only Fake adapter, whose
  listing a test sets and whose deletes it sees, and the off-site step
  pruning a stored Local destination after a real backup reached it.

  `async: false`: `Application` env (the backup directory, the adapters, the
  rclone remote) and PATH are VM-global.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.Test.BackupDestinations, only: [fake_config: 1]

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Destination, DestinationConfig, DirId, Retention}
  alias KilnCMS.Backups.Destination.{Rclone, Sftp}
  alias KilnCMS.Backups.Destination.Sftp.{HostKeyAlert, PendingRefusals}
  alias KilnCMS.Backups.Retention.Policy
  alias KilnCMS.Test.{BackupChain, BackupSchedules, MuteDestinations, SftpServer}
  alias KilnCMS.Test.MuteDestinations.{Chatty, Mute}

  @moduletag :capture_log

  @day 86_400
  # Every unit below is years old by its stamp; `now` is fixed.
  @now DateTime.to_unix(~U[2026-11-15 12:00:00Z])
  @a "20200101-000000"
  @f "20200115-000000"
  @b "20200201-000000"
  @c "20200301-000000"

  defmodule Bare do
    @moduledoc "A destination adapter that declares no `supports/0`."
    use Kiln.BackupDestination

    @impl Kiln.BackupDestination
    def kind, do: "bare_test"
    @impl Kiln.BackupDestination
    def label, do: "Bare (test)"
    @impl Kiln.BackupDestination
    def fields, do: []
    @impl Kiln.BackupDestination
    def validate(_config), do: :ok
    @impl Kiln.BackupDestination
    def test(_config), do: :ok
    @impl Kiln.BackupDestination
    def put(_config, _file, _opts), do: :ok

    @impl Kiln.BackupDestination
    def list(config) do
      send(config.settings["notify"], {:bare, :list})
      {:ok, []}
    end

    @impl Kiln.BackupDestination
    def get(_config, _ref, _to), do: :ok

    @impl Kiln.BackupDestination
    def delete(config, _ref) do
      send(config.settings["notify"], {:bare, :delete})
      :ok
    end

    @impl Kiln.BackupDestination
    def describe(_config), do: "bare"
  end

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_dret_#{System.unique_integer([:positive])}")
    dir = Path.join(base, "backups")
    for sub <- ["db", "media", ".work"], do: File.mkdir_p!(Path.join(dir, sub))

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    original_dest = Application.get_env(:kiln_cms, KilnCMS.Backups.Destination, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original, enabled: true, dir: dir, media_dir: nil, keep_days: 14)
    )

    path = System.get_env("PATH")

    on_exit(fn ->
      System.put_env("PATH", path)
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      Application.put_env(:kiln_cms, KilnCMS.Backups.Destination, original_dest)
      File.rm_rf!(base)
    end)

    # The backup directory's id: only its in-app runs' backups are pruned.
    {:ok, dir_id} = DirId.local(dir)

    %{base: base, dir: dir, dir_id: dir_id, key: "dest:" <> Ecto.UUID.generate()}
  end

  # -- helpers ---------------------------------------------------------------

  # A db unit as a destination lists it: the dump and its sidecar.
  defp listed(stamp, mtime \\ nil) do
    mtime = mtime || DateTime.from_unix!(@now - 400 * @day)

    [
      %{subdir: "db", name: "kiln-db-#{stamp}.dump", bytes: 10, mtime: mtime},
      %{subdir: "db", name: Artifact.sidecar_name(:db, stamp), bytes: 80, mtime: mtime}
    ]
  end

  # A finished app run of `stamp` whose dump was sent to each of `keys`;
  # `attrs` go to its start. Its `dir_id` is the backup directory's own
  # (created when there is none) unless `attrs` names another, or nil.
  defp run!(stamp, keys, status \\ :succeeded, attrs \\ %{}) do
    attrs = Map.put_new_lazy(attrs, :dir_id, fn -> own_dir_id() end)

    {:ok, artifact} =
      Artifact.from_manifest(%{kind: "db", path: "db/kiln-db-#{stamp}.dump", verified: true})

    sent = Map.new(keys, &{&1, %{"status" => "ok"}})
    artifact = Map.update!(artifact, :destinations, &Map.merge(&1, sent))

    run =
      Backups.start_run!(
        Map.merge(
          %{stamp: stamp, trigger: "manual", started_at: ~U[2020-01-01 00:00:00Z]},
          attrs
        ),
        actor: Backups.system()
      )

    case status do
      :succeeded ->
        Backups.finish_run!(run, %{artifacts: [artifact]}, actor: Backups.system())

      :failed ->
        Backups.fail_run!(run, %{artifacts: [artifact]}, actor: Backups.system())

      :running ->
        Backups.record_run_progress!(run, %{artifacts: [artifact]}, actor: Backups.system())
    end
  end

  # A cron-made run of `stamp`, imported, whose dump cron sent to `key`.
  defp imported!(stamp, key) do
    {:ok, artifact} =
      Artifact.from_manifest(%{kind: "db", path: "db/kiln-db-#{stamp}.dump", verified: true})

    artifact = Map.update!(artifact, :destinations, &Map.put(&1, key, %{"status" => "ok"}))
    at = ~U[2020-01-01 00:00:00Z]

    Backups.import_run!(
      %{
        stamp: stamp,
        trigger: "cron",
        status: :succeeded,
        components: [:db],
        started_at: at,
        finished_at: at,
        artifacts: [artifact]
      },
      actor: Backups.system()
    )
  end

  defp own_dir_id do
    {:ok, id} = DirId.local(Backups.dir())
    id
  end

  defp stored(stamp), do: Backups.get_run_by_stamp!(stamp, actor: Backups.system())

  defp prune(dir, config, opts \\ []) do
    Retention.run_on_destination(
      dir,
      config,
      Keyword.merge([policy: Policy.legacy(14), now: @now], opts)
    )
  end

  defp fake(key, settings), do: %{fake_config(settings) | key: key}

  # Every delete the Fake was asked for, in order.
  defp deletes do
    receive do
      {:fake_destination, :delete, [%{name: name}], _pid} -> [name | deletes()]
    after
      0 -> []
    end
  end

  defp dump_and_sidecar(stamp), do: ["kiln-db-#{stamp}.dump", Artifact.sidecar_name(:db, stamp)]

  # -- the plan, against the Fake ----------------------------------------------

  describe "run_on_destination/3" do
    test "deletes only owned, aged units, data before the sidecar; never the newest verified " <>
           "or the newest complete",
         %{dir: dir, key: key} do
      run!(@a, [key])
      run!(@b, [key])
      # Newest by stamp, its run failed: the newest complete, not verified.
      run!(@c, [key], :failed)

      config = fake(key, %{"entries" => listed(@a) ++ listed(@b) ++ listed(@c)})

      assert {:ok, %{deleted: deleted, units: 1, stopped: nil, unowned: []}} =
               prune(dir, config)

      assert deleted == dump_and_sidecar(@a)
      assert deletes() == dump_and_sidecar(@a)
    end

    test "leaves a unit this installation has no record of sending there, and reports it", %{
      dir: dir,
      key: key
    } do
      run!(@a, [key])
      run!(@b, [key])
      # Sent somewhere else: the same kind of record, another key.
      run!(@f, ["dest:" <> Ecto.UUID.generate()])
      other = "20200110-000000"

      config =
        fake(key, %{"entries" => listed(@a) ++ listed(@f) ++ listed(other) ++ listed(@b)})

      assert {:ok, %{deleted: deleted, unowned: unowned}} = prune(dir, config)
      assert deleted == dump_and_sidecar(@a)
      assert Enum.map(unowned, & &1.stamp) |> Enum.sort() == [other, @f]
      refute Enum.any?(deletes(), &(&1 =~ @f or &1 =~ other))
    end

    test "marks the deleted files pruned under that key on their runs, and nothing else", %{
      dir: dir,
      key: key
    } do
      run!(@a, [key])
      run!(@b, [key])

      assert {:ok, %{deleted: [_, _]}} =
               prune(dir, fake(key, %{"entries" => listed(@a) ++ listed(@b)}))

      assert [%{destinations: pruned}] = stored(@a).artifacts
      assert pruned[key]["status"] == "pruned"
      assert pruned["local"]["status"] == "ok"

      assert [%{destinations: kept}] = stored(@b).artifacts
      assert kept[key]["status"] == "ok"
    end

    test "a local .keep pins the remote unit", %{dir: dir, key: key} do
      run!(@a, [key])
      run!(@b, [key])
      File.write!(Path.join([dir, "db", Artifact.keep_name(@a)]), "")

      assert {:ok, %{deleted: []}} =
               prune(dir, fake(key, %{"entries" => listed(@a) ++ listed(@b)}))

      assert deletes() == []
    end

    test "keeps a unit in flight: a local .work directory, or a running run", %{
      dir: dir,
      key: key
    } do
      run!(@a, [key])
      run!(@f, [key], :running)
      run!(@b, [key])
      File.mkdir_p!(Path.join([dir, ".work", @a]))

      config = fake(key, %{"entries" => listed(@a) ++ listed(@f) ++ listed(@b)})

      assert {:ok, %{deleted: []}} = prune(dir, config)
      assert deletes() == []
    end

    test "a unit's age is the later of its remote mtime and its stamp", %{dir: dir, key: key} do
      run!(@a, [key])
      run!(@f, [key])
      run!(@b, [key])

      # Copied two days ago: young, whatever its stamp says.
      recent = DateTime.from_unix!(@now - 2 * @day)
      # A store that reports no mtime: aged by the stamp alone.
      unknown =
        Enum.map(listed(@f), &Map.put(&1, :mtime, nil))

      config = fake(key, %{"entries" => listed(@a, recent) ++ unknown ++ listed(@b)})

      assert {:ok, %{deleted: deleted}} = prune(dir, config)
      assert deleted == dump_and_sidecar(@f)
    end

    test "an SFTP refusal waiting to be stamped doesn't hold up another kind (#3767)", %{
      dir: dir,
      key: key
    } do
      on_exit(&PendingRefusals.clear/0)
      PendingRefusals.clear()
      PendingRefusals.keep(Ash.UUID.generate(), "SHA256:x", DateTime.utc_now())
      run!(@a, [key])
      run!(@b, [key])

      assert {:ok, %{deleted: [_, _]}} =
               prune(dir, fake(key, %{"entries" => listed(@a) ++ listed(@b)}))

      # Not its business: left for an SFTP destination's pass.
      assert [_kept] = PendingRefusals.all()
    end

    test "dry_run returns the plan and deletes nothing (#3456)", %{dir: dir, key: key} do
      run!(@a, [key])
      run!(@b, [key])
      config = fake(key, %{"entries" => listed(@a) ++ listed(@b)})

      assert {:ok, %{deleted: [], units: 0, stopped: nil, plan: plan}} =
               prune(dir, config, dry_run: true)

      assert Enum.map(plan.delete, & &1.stamp) == [@a]
      assert Enum.map(plan.keep, & &1.stamp) == [@b]
      assert deletes() == []

      assert [%{destinations: destinations}] = stored(@a).artifacts
      assert destinations[key]["status"] == "ok"
    end

    test "dry_run still refuses a blocked destination, listing nothing (#3456)", %{dir: dir} do
      env_remote!("offsite:kiln")
      config = fake("dest:" <> Ecto.UUID.generate(), %{"entries" => listed(@a)})

      assert {:error, :env_overlap_unknown} = prune(dir, config, dry_run: true)
      refute_received {:fake_destination, :list, _, _}
    end

    test "a listing that fails deletes nothing", %{dir: dir, key: key} do
      run!(@a, [key])

      config =
        fake(key, %{"list_mode" => "fail", "entries" => listed(@a) ++ listed(@b)})

      assert {:error, {:list, message} = reason} = prune(dir, config)
      refute message =~ "fake-secret-token-123"
      assert Retention.describe(reason) =~ "couldn't list the destination"
      assert deletes() == []
    end

    test "a policy that can't be read deletes nothing", %{dir: dir, key: key} do
      run!(@a, [key])
      run!(@b, [key])
      config = fake(key, %{"entries" => listed(@a) ++ listed(@b)})

      assert {:error, {:policy, :nope}} =
               prune(dir, config, policy: fn -> {:error, :nope} end)

      assert deletes() == []
    end

    test "stops at a delete that times out", %{dir: dir, key: key} do
      for stamp <- [@a, @f, @b], do: run!(stamp, [key])

      config =
        fake(key, %{
          "delete_mode" => "sleep",
          "sleep_ms" => 5_000,
          "entries" => listed(@a) ++ listed(@f) ++ listed(@b)
        })

      # The step has an hour left; the delete's own bound stops it (#2950).
      step_deadline = System.monotonic_time(:millisecond) + :timer.hours(1)
      started = System.monotonic_time(:millisecond)

      assert {:ok, %{deleted: [], units: 0, stopped: {:delete, name, reason}}} =
               prune(dir, config, deadline: step_deadline, delete_call_ms: 100)

      assert System.monotonic_time(:millisecond) - started < 4_000

      assert name == "kiln-db-#{@a}.dump"
      assert KilnCMS.Backups.Destination.timed_out?(reason)
      # One delete asked for; nothing after it.
      assert deletes() == [name]
      assert [%{destinations: %{^key => %{"status" => "ok"}}}] = stored(@a).artifacts
    end

    test "an adapter without supports/0 deletes nothing, and isn't even listed", %{
      dir: dir,
      key: key
    } do
      Application.put_env(:kiln_cms, KilnCMS.Backups.Destination,
        extra_adapters: [KilnCMS.Test.BackupDestinations.Fake, Bare]
      )

      config = %{fake(key, %{}) | kind: "bare_test"}

      assert {:error, :unsupported} = prune(dir, config)
      refute_received {:bare, _}
    end

    test "a listing that hangs is cut at its own bound, long before the step's deadline " <>
           "(#2950)",
         %{dir: dir, key: key} do
      run!(@a, [key])

      config =
        fake(key, %{
          "list_mode" => "sleep",
          "sleep_ms" => 10_000,
          "entries" => listed(@a) ++ listed(@b)
        })

      step_deadline = System.monotonic_time(:millisecond) + :timer.hours(1)
      started = System.monotonic_time(:millisecond)

      assert {:error, {:list, reason}} =
               prune(dir, config, deadline: step_deadline, list_call_ms: 100)

      assert KilnCMS.Backups.Destination.timed_out?(reason)
      assert System.monotonic_time(:millisecond) - started < 5_000
      assert deletes() == []
    end

    test "the step's deadline still bounds a call when it comes before the call's own",
         %{dir: dir, key: key} do
      config = fake(key, %{"list_mode" => "sleep", "sleep_ms" => 10_000})
      started = System.monotonic_time(:millisecond)

      assert {:error, {:list, reason}} =
               prune(dir, config, deadline: System.monotonic_time(:millisecond) + 100)

      assert KilnCMS.Backups.Destination.timed_out?(reason)
      assert System.monotonic_time(:millisecond) - started < 5_000
    end

    test "the env destination is not pruned while BACKUP_RCLONE_REMOTE_PRUNE is off", %{
      dir: dir
    } do
      env_remote!("r2:kiln")
      env_key = Destination.env_key("r2:kiln")
      {:ok, dir_id} = DirId.local(dir)
      run!(@a, [env_key], :succeeded, %{dir_id: dir_id})
      run!(@b, [env_key], :succeeded, %{dir_id: dir_id})

      config = fake(env_key, %{"entries" => listed(@a) ++ listed(@b)})

      assert {:error, :not_prunable} = prune(dir, config)
      refute_received {:fake_destination, :list, _, _}
      assert deletes() == []
    end
  end

  # -- a plugin that doesn't answer (#4043) --------------------------------------

  describe "run_on_destination/3 while a plugin doesn't say what its adapter can do (#4043)" do
    defp mute_config(key), do: %Config{key: key, id: nil, kind: "mute_test", settings: %{}}

    setup %{key: key} do
      MuteDestinations.install!([Mute], entries: listed(@a) ++ listed(@b))
      run!(@a, [key])
      run!(@b, [key])
      :ok
    end

    test "nothing is listed, deleted or marked pruned, whichever way it fails", %{
      dir: dir,
      key: key
    } do
      for callback <- [:kind, :supports],
          mode <- [:sleep, :raise, :exit, :malformed] do
        MuteDestinations.mute!(Mute, callback, mode)

        assert prune(dir, mute_config(key)) == {:error, :plugin_unanswered}, "#{callback} #{mode}"
        MuteDestinations.mute!(Mute, callback, nil)
      end

      assert MuteDestinations.did() == []
      assert [%{destinations: %{^key => %{"status" => "ok"}}}] = stored(@a).artifacts
      assert [%{destinations: %{^key => %{"status" => "ok"}}}] = stored(@b).artifacts
    end

    test "the same pass prunes once it answers", %{dir: dir, key: key} do
      assert {:ok, %{units: 1, stopped: nil}} = prune(dir, mute_config(key))
      assert [{Mute, :list} | deletes] = MuteDestinations.did()
      assert deletes == [{Mute, :delete}, {Mute, :delete}]
      assert [%{destinations: %{^key => %{"status" => "pruned"}}}] = stored(@a).artifacts
    end
  end

  # -- BACKUP_RCLONE_REMOTE, by opt-in (#2950) ----------------------------------

  # A stored destination is pruned only of what in-app backups of this
  # backup directory sent there, or of a directory it adopted for this one:
  # a database restored on another server carries the original server's
  # destinations and run history, and must not prune that server's backups.
  describe "run_on_destination/3: whose backups a stored destination prunes" do
    defp stored_adoptions(row),
      do: Backups.get_backup_destination!(row.id, actor: Backups.system()).adoptions

    defp adoption(dir_id, adopted_by),
      do: %{
        "dir_id" => dir_id,
        "adopted_by" => adopted_by,
        "adopted_at" => "2026-11-19T00:00:00Z"
      }

    test "only this directory's in-app backups; another directory's, cron's and a run " <>
           "with no directory are kept",
         %{dir: dir, key: key} do
      other = "20200105-000000"
      no_dir = "20200108-000000"

      run!(@a, [key])
      run!(other, [key], :succeeded, %{dir_id: Ecto.UUID.generate()})
      run!(no_dir, [key], :succeeded, %{dir_id: nil})
      imported!(@f, key)
      run!(@b, [key])

      config = fake(key, %{"entries" => Enum.flat_map([@a, other, no_dir, @f, @b], &listed/1)})

      assert {:ok, %{deleted: deleted, unowned: unowned, other_directory: elsewhere}} =
               prune(dir, config)

      assert deleted == dump_and_sidecar(@a)
      assert deletes() == dump_and_sidecar(@a)
      assert Enum.map(unowned, & &1.stamp) |> Enum.sort() == Enum.sort([other, no_dir, @f])
      assert Enum.map(elsewhere, & &1.stamp) == [other]
    end

    # #2225: a set a later release recorded with an origin this one doesn't
    # know, or one a rescan found (#3838), written by raw SQL over an otherwise
    # owned row: this directory's, sent here, aged out.
    for {origin, loaded} <- [
          {"elsewhere", %KilnCMS.Types.UnknownAtom{value: "elsewhere"}},
          {"found", :found}
        ] do
      test "a run of origin #{origin} is never deleted", %{
        dir: dir,
        key: key
      } do
        run!(@a, [key])
        foreign = run!(@f, [key])
        run!(@b, [key])

        KilnCMS.Repo.query!("UPDATE backup_runs SET origin = $2 WHERE id = $1::text::uuid", [
          foreign.id,
          unquote(origin)
        ])

        config = fake(key, %{"entries" => Enum.flat_map([@a, @f, @b], &listed/1)})

        assert {:ok, %{deleted: deleted}} = prune(dir, config)
        assert deleted == dump_and_sidecar(@a)
        refute Enum.any?(deletes(), &(&1 =~ @f))

        assert %{origin: loaded, artifacts: [artifact]} = stored(@f)
        assert loaded == unquote(Macro.escape(loaded))
        assert artifact.destinations[key] == %{"status" => "ok"}
      end
    end

    test "a directory it adopted for this one is pruned too", %{
      dir: dir,
      dir_id: dir_id,
      key: key
    } do
      retired = Ecto.UUID.generate()
      run!(@a, [key], :succeeded, %{dir_id: retired})
      run!(@b, [key])

      config = fake(key, %{"entries" => listed(@a) ++ listed(@b)})

      assert {:ok, %{deleted: [], other_directory: [%{stamp: @a}]}} = prune(dir, config)

      assert {:ok, %{deleted: deleted, other_directory: []}} =
               prune(dir, config, adoptions: [adoption(retired, [dir_id])])

      assert deleted == dump_and_sidecar(@a)
    end

    test "an adoption made for another backup directory doesn't apply to this one", %{
      dir: dir,
      key: key
    } do
      retired = Ecto.UUID.generate()
      run!(@a, [key], :succeeded, %{dir_id: retired})
      run!(@b, [key])

      config = fake(key, %{"entries" => listed(@a) ++ listed(@b)})
      adoptions = [adoption(retired, [Ecto.UUID.generate()])]

      assert {:ok, %{deleted: [], other_directory: [%{stamp: @a}]}} =
               prune(dir, config, adoptions: adoptions)

      assert deletes() == []
    end

    test "a database restored on another server deletes none of the original server's " <>
           "backups, its adoptions included",
         %{dir: dir, key: key} do
      # The original server's directory, and one it had adopted.
      production = Ecto.UUID.generate()
      adopted_there = Ecto.UUID.generate()
      newer = "20200401-000000"

      run!(@a, [key], :succeeded, %{dir_id: production})
      run!(@f, [key], :succeeded, %{dir_id: adopted_there})
      run!(@b, [key], :succeeded, %{dir_id: production})
      run!(@c, [key], :succeeded, %{dir_id: production})
      run!(newer, [key], :succeeded, %{dir_id: production})

      config = fake(key, %{"entries" => Enum.flat_map([@a, @f, @b, @c, newer], &listed/1)})
      adoptions = [adoption(adopted_there, [production])]

      # This server's directory has an id of its own (the setup's).
      assert {:ok, %{deleted: [], units: 0, other_directory: elsewhere}} =
               prune(dir, config, adoptions: adoptions)

      # All but the newest, which the keep rules hold anyway.
      assert Enum.map(elsewhere, & &1.stamp) |> Enum.sort() == Enum.sort([@a, @f, @b, @c])
      assert deletes() == []

      for stamp <- [@a, @f, @b, @c] do
        assert [%{destinations: %{^key => %{"status" => "ok"}}}] = stored(stamp).artifacts
      end
    end

    test "each adopted directory's unit is checked against the row right before its delete: " <>
           "an adoption removed after the pass read it deletes nothing more",
         %{dir: dir, dir_id: dir_id} do
      row = KilnCMS.Test.BackupDestinations.destination!()
      key = "dest:" <> row.id
      retired = Ecto.UUID.generate()
      run!(@a, [key], :succeeded, %{dir_id: retired})
      run!(@f, [key], :succeeded, %{dir_id: retired})
      run!(@b, [key])
      run!(@c, [key])

      config = %{
        fake(key, %{"entries" => Enum.flat_map([@a, @f, @b, @c], &listed/1)})
        | id: row.id
      }

      # What the pass read when it started; the row no longer adopts it.
      read_at_start = [adoption(retired, [dir_id])]

      assert {:ok, %{deleted: deleted}} = prune(dir, config, adoptions: read_at_start)
      assert deleted == dump_and_sidecar(@b)
      assert deletes() == dump_and_sidecar(@b)

      # Adopted on the row too: both go.
      Backups.adopt_backup_directories!(row, %{adopt: [retired]},
        actor: BackupSchedules.platform_admin()
      )

      config = %{
        config
        | settings: Map.put(config.settings, "entries", Enum.flat_map([@a, @f, @c], &listed/1))
      }

      assert {:ok, %{deleted: deleted}} =
               prune(dir, config, adoptions: stored_adoptions(row))

      assert Enum.sort(deleted) == Enum.sort(dump_and_sidecar(@a) ++ dump_and_sidecar(@f))
    end

    test "a backup directory with no .kiln-dir-id, or a malformed one, deletes nothing", %{
      dir: dir,
      key: key
    } do
      run!(@a, [key])
      run!(@b, [key])
      config = fake(key, %{"entries" => listed(@a) ++ listed(@b)})

      File.write!(DirId.path(dir), "not an id\n")
      assert {:error, {:dir_id, :malformed_dir_id} = reason} = prune(dir, config)
      assert Retention.describe(reason) =~ "couldn't read the backup directory's id"

      File.rm!(DirId.path(dir))
      assert {:error, {:dir_id, :enoent}} = prune(dir, config)

      refute_received {:fake_destination, :list, _, _}
      assert deletes() == []
    end
  end

  describe "destination_plan/5" do
    test "with no owners, nothing is deleted", %{dir: dir, dir_id: dir_id, key: key} do
      run!(@a, [key])
      run!(@b, [key])
      {:ok, local} = Retention.scan(dir)

      inventory =
        Retention.destination_inventory(key, listed(@a) ++ listed(@b), local, @now)

      runs = Map.new([@a, @b], &{&1, stored(&1)})
      policy = Policy.legacy(14)

      for opts <- [[], [owners: nil], [owners: []]] do
        plan = Retention.destination_plan(inventory, runs, policy, @now, opts)
        assert plan.delete == []
        assert [%{stamp: @a}] = plan.unowned
      end

      assert %{delete: [%{stamp: @a}]} =
               Retention.destination_plan(inventory, runs, policy, @now, owners: [dir_id])
    end
  end

  describe "destination_plan/5 and encrypted (.age) files (#3824)" do
    test "an .age copy Kiln didn't send, beside the dump it did, is never deleted", %{
      dir: dir,
      dir_id: dir_id,
      key: key
    } do
      run!(@a, [key])
      run!(@b, [key])
      {:ok, local} = Retention.scan(dir)
      mtime = DateTime.from_unix!(@now - 400 * @day)
      operator_copy = %{subdir: "db", name: "kiln-db-#{@a}.dump.age", bytes: 10, mtime: mtime}

      inventory =
        Retention.destination_inventory(
          key,
          [operator_copy | listed(@a)] ++ listed(@b),
          local,
          @now
        )

      runs = Map.new([@a, @b], &{&1, stored(&1)})

      assert %{delete: [%{stamp: @a, files: files}]} =
               Retention.destination_plan(inventory, runs, Policy.legacy(14), @now,
                 owners: [dir_id]
               )

      assert files == dump_and_sidecar(@a)
    end

    test "an .age copy beside the newest dump doesn't cost it its newest slot", %{
      dir: dir,
      dir_id: dir_id,
      key: key
    } do
      run!(@a, [key])
      run!(@b, [key])
      {:ok, local} = Retention.scan(dir)
      mtime = DateTime.from_unix!(@now - 400 * @day)
      operator_copy = %{subdir: "db", name: "kiln-db-#{@b}.dump.age", bytes: 10, mtime: mtime}

      inventory =
        Retention.destination_inventory(
          key,
          listed(@a) ++ [operator_copy | listed(@b)],
          local,
          @now
        )

      assert Retention.complete?(inventory.units[{@b, :db}])

      runs = Map.new([@a, @b], &{&1, stored(&1)})

      plan =
        Retention.destination_plan(inventory, runs, Policy.legacy(14), @now, owners: [dir_id])

      # Both copies of @b stay, past keep days: it is the newest whole dump.
      assert [%{stamp: @a, files: files}] = plan.delete
      assert files == dump_and_sidecar(@a)
      assert %{files: kept} = Enum.find(plan.keep, &(&1.stamp == @b and &1.kind == :db))
      assert Enum.sort(kept) == Enum.sort(["kiln-db-#{@b}.dump.age" | dump_and_sidecar(@b)])
    end

    test "a unit whose only data file is an unrecorded .age is kept as not sent here", %{
      dir: dir,
      dir_id: dir_id,
      key: key
    } do
      run!(@a, [key])
      run!(@b, [key])
      {:ok, local} = Retention.scan(dir)
      mtime = DateTime.from_unix!(@now - 400 * @day)

      only_age = [
        %{subdir: "db", name: "kiln-db-#{@a}.dump.age", bytes: 10, mtime: mtime},
        %{subdir: "db", name: Artifact.sidecar_name(:db, @a), bytes: 80, mtime: mtime}
      ]

      inventory = Retention.destination_inventory(key, only_age ++ listed(@b), local, @now)
      runs = Map.new([@a, @b], &{&1, stored(&1)})

      plan =
        Retention.destination_plan(inventory, runs, Policy.legacy(14), @now, owners: [dir_id])

      assert plan.delete == []
      assert [%{stamp: @a}] = plan.unowned
    end

    test "a sidecar an earlier pass left behind is still deleted", %{
      dir: dir,
      dir_id: dir_id,
      key: key
    } do
      run!(@a, [key])
      run!(@b, [key])
      {:ok, local} = Retention.scan(dir)
      [_dump, sidecar] = listed(@a)

      inventory = Retention.destination_inventory(key, [sidecar] ++ listed(@b), local, @now)
      runs = Map.new([@a, @b], &{&1, stored(&1)})

      assert %{delete: [%{stamp: @a, files: [name]}]} =
               Retention.destination_plan(inventory, runs, Policy.legacy(14), @now,
                 owners: [dir_id]
               )

      assert name == Artifact.sidecar_name(:db, @a)
    end
  end

  describe "run_on_destination/3 on BACKUP_RCLONE_REMOTE_PRUNE" do
    setup %{dir: dir} do
      env_remote!("r2:kiln")
      prune_env!(true)
      {:ok, dir_id} = DirId.local(dir)
      env_key = Destination.env_key("r2:kiln")
      %{dir_id: dir_id, env_key: env_key}
    end

    test "deletes only what an in-app run of this backup directory sent there", %{
      dir: dir,
      dir_id: dir_id,
      env_key: env_key
    } do
      other_dir = "20200105-000000"
      no_dir = "20200108-000000"
      foreign = "20200110-000000"

      run!(@a, [env_key], :succeeded, %{dir_id: dir_id})
      # Cron's copy, recorded under the same key.
      imported!(@f, env_key)
      # An in-app run of another backup directory.
      run!(other_dir, [env_key], :succeeded, %{dir_id: Ecto.UUID.generate()})
      # An in-app run that recorded no directory.
      run!(no_dir, [env_key], :succeeded, %{dir_id: nil})
      run!(@b, [env_key], :succeeded, %{dir_id: dir_id})

      config =
        fake(env_key, %{
          "entries" => Enum.flat_map([@a, other_dir, no_dir, foreign, @f, @b], &listed/1)
        })

      assert {:ok, %{deleted: deleted, units: 1, unowned: unowned, stopped: nil}} =
               prune(dir, config)

      assert deleted == dump_and_sidecar(@a)
      assert deletes() == dump_and_sidecar(@a)

      assert Enum.map(unowned, & &1.stamp) |> Enum.sort() ==
               Enum.sort([other_dir, no_dir, foreign, @f])

      assert [%{destinations: %{^env_key => %{"status" => "pruned"}}}] = stored(@a).artifacts
      assert [%{destinations: %{^env_key => %{"status" => "ok"}}}] = stored(@f).artifacts
    end

    test "a backup directory with no .kiln-dir-id deletes nothing", %{
      dir: dir,
      dir_id: dir_id,
      env_key: env_key
    } do
      run!(@a, [env_key], :succeeded, %{dir_id: dir_id})
      run!(@b, [env_key], :succeeded, %{dir_id: dir_id})
      File.rm!(DirId.path(dir))

      config = fake(env_key, %{"entries" => listed(@a) ++ listed(@b)})

      assert {:error, {:dir_id, :enoent} = reason} = prune(dir, config)
      assert Retention.describe(reason) =~ "couldn't read the backup directory's id"
      refute_received {:fake_destination, :list, _, _}
    end

    test "a config resolved for another remote is not the env destination", %{dir: dir} do
      config = fake(Destination.env_key("r2:elsewhere"), %{})

      assert {:error, :not_prunable} = prune(dir, config)
      refute_received {:fake_destination, :list, _, _}
    end

    test "a plugin's stored destination, even a disabled one, blocks it; nothing is listed", %{
      dir: dir,
      dir_id: dir_id,
      env_key: env_key
    } do
      run!(@a, [env_key], :succeeded, %{dir_id: dir_id})
      run!(@b, [env_key], :succeeded, %{dir_id: dir_id})
      KilnCMS.Test.BackupDestinations.destination!(%{enabled: false})

      config = fake(env_key, %{"entries" => listed(@a) ++ listed(@b)})

      assert {:error, :destination_unknown = reason} = prune(dir, config)
      assert Retention.describe(reason) =~ "can't be told"
      refute_received {:fake_destination, :list, _, _}
      assert deletes() == []
    end

    test "an S3 destination blocks it", %{dir: dir, env_key: env_key} do
      KilnCMS.Test.BackupDestinations.destination!(%{
        kind: "s3",
        settings: %{"endpoint" => "https://s3.test", "region" => "auto", "bucket" => "kiln"},
        secrets: %{"access_key_id" => "AKIDTEST", "secret_access_key" => "s3-secret-test"}
      })

      assert {:error, :destination_s3 = reason} = prune(dir, fake(env_key, %{}))

      assert Retention.describe(reason) ==
               "an S3 backup destination can't be compared with BACKUP_RCLONE_REMOTE"

      refute_received {:fake_destination, :list, _, _}
    end

    @tag :tmp_dir
    test "a destination that overlaps it blocks it; one beside it doesn't", %{
      dir: dir,
      tmp_dir: tmp_dir
    } do
      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :local_destination_roots, [
          tmp_dir
        ])
      )

      site = Path.join(tmp_dir, "site")
      File.mkdir_p!(site)

      Backups.create_backup_destination!(
        %{name: "Disk", kind: "local", settings: %{"path" => site}},
        actor: BackupSchedules.platform_admin()
      )

      # A plain path is a local directory to rclone, compared as one.
      beside = Path.join(tmp_dir, "remote")
      env_remote!(beside)
      assert {:ok, %{deleted: []}} = prune(dir, fake(Destination.env_key(beside), %{}))
      assert_received {:fake_destination, :list, _, _}

      # The env remote moved over the stored destination since it was saved.
      env_remote!(tmp_dir)

      assert {:error, :destination_overlap} =
               prune(dir, fake(Destination.env_key(tmp_dir), %{}))

      refute_received {:fake_destination, :list, _, _}
    end
  end

  # -- the env destination's notice in the status (#2950) ----------------------

  describe "the env destination's retention notice" do
    setup %{dir: dir} do
      env_remote!("r2:kiln")
      {:ok, dir_id} = DirId.local(dir)

      KilnCMS.Backups.Notices.retention(
        {:env, Destination.env_key("r2:kiln"), "r2:kiln", dir},
        {:skipped, :destination_unknown}
      )

      %{dir_id: dir_id}
    end

    test "shows in the status while BACKUP_RCLONE_REMOTE_PRUNE is on", %{dir_id: dir_id} do
      prune_env!(true)
      key = Destination.env_key("r2:kiln")

      assert [
               %{
                 scope: {:destination, ^key},
                 label: "r2:kiln",
                 outcome: :skipped,
                 dir_id: ^dir_id
               }
             ] = Backups.status().retention
    end

    test "is hidden while it is off" do
      prune_env!(false)
      assert Backups.status().retention == []
    end

    test "is hidden when no live node has its backup directory", %{base: base} do
      prune_env!(true)
      # This node now writes to another directory, and no heartbeat names
      # the old one.
      other = Path.join(base, "elsewhere")
      File.mkdir_p!(other)
      DirId.local(other)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :dir, other)
      )

      assert Backups.status().retention == []
    end
  end

  # -- each destination's state (#3459) ---------------------------------------

  describe "prune_states/2" do
    defp state_row(name, settings, attrs \\ %{}) do
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          name: name,
          kind: "rclone",
          settings: settings,
          enabled: true,
          prune: true
        },
        attrs
      )
    end

    @env_entry %{"key" => "rclone:r2:kiln", "kind" => "rclone", "label" => "r2:kiln"}

    test "the env destination first, then every row in order: on, off or blocked, and why" do
      outer = state_row("Outer", %{"remote_name" => "r2", "path" => "site"})
      # Disabled, so off itself, but it still overlaps the outer one.
      inner =
        state_row("Inner", %{"remote_name" => "r2", "path" => "site/inner"}, %{enabled: false})

      apart = state_row("Apart", %{"remote_name" => "b2", "path" => "kiln"})
      unpruned = state_row("Unpruned", %{"remote_name" => "b2", "path" => "x"}, %{prune: false})
      rows = [outer, inner, apart, unpruned]

      opts = [env: @env_entry, env_location: {:rclone, "r2", ["kiln"]}, env_prune?: true]

      assert Retention.prune_states(rows, opts) == [
               %{key: "rclone:r2:kiln", id: nil, state: :on, reason: nil},
               %{
                 key: "dest:" <> outer.id,
                 id: outer.id,
                 state: :blocked,
                 reason: :destination_overlap
               },
               %{key: "dest:" <> inner.id, id: inner.id, state: :off, reason: nil},
               %{key: "dest:" <> apart.id, id: apart.id, state: :on, reason: nil},
               %{key: "dest:" <> unpruned.id, id: unpruned.id, state: :off, reason: nil}
             ]
    end

    test "the env destination: off while its switch is off, blocked by rows it can't tell " <>
           "apart, or by rows that can't be read; absent when unset" do
      opts = [env: @env_entry, env_location: {:rclone, "r2", ["kiln"]}]

      assert [%{id: nil, state: :off, reason: nil}] =
               Retention.prune_states([], [env_prune?: false] ++ opts)

      plugin = state_row("Plugin", %{}, %{kind: "fake", enabled: false})

      assert [%{id: nil, state: :blocked, reason: :destination_unknown}, %{state: :off}] =
               Retention.prune_states([plugin], [env_prune?: true] ++ opts)

      assert [%{id: nil, state: :blocked, reason: :unreadable}] =
               Retention.prune_states(:unreadable, [env_prune?: true] ++ opts)

      assert Retention.prune_states(:unreadable, env: nil, env_location: nil) == []
    end
  end

  # -- the shared rule (#2950) ----------------------------------------------

  describe "prune_blocker/3" do
    defp row(kind, settings), do: %{id: Ecto.UUID.generate(), kind: kind, settings: settings}

    defp stored_config(%{id: id, kind: kind, settings: settings}),
      do: %Config{id: id, key: "dest:" <> id, kind: kind, settings: settings}

    @env {:rclone, "r2", ["kiln"]}
    @s3 %{"endpoint" => "https://s3.test", "region" => "auto", "bucket" => "kiln"}

    test "the env destination: clear with no rows, or rows that can be told apart from it" do
      assert Retention.prune_blocker(:env, [], @env) == nil

      rows = [
        row("rclone", %{"remote_name" => "r2", "path" => "other"}),
        row("rclone", %{"remote_name" => "b2", "path" => "kiln"}),
        row("local", %{"path" => "/mnt/nas/kiln"})
      ]

      assert Retention.prune_blocker(:env, rows, @env) == nil
    end

    test "the env destination: blocked by any row it can't be told apart from" do
      assert Retention.prune_blocker(:env, [row("fake", %{})], @env) == :destination_unknown
      assert Retention.prune_blocker(:env, [row("s3", @s3)], @env) == :destination_s3

      inside = row("rclone", %{"remote_name" => "r2", "path" => "kiln/site"})
      assert Retention.prune_blocker(:env, [inside], @env) == :destination_overlap

      above = row("rclone", %{"remote_name" => "r2", "path" => ""})
      assert Retention.prune_blocker(:env, [above], @env) == :destination_overlap

      assert Retention.prune_blocker(:env, [], nil) == :not_prunable
    end

    test "a local env remote: a plain path is compared as a directory, an inline :local: " <>
           "backend by its name" do
      local = row("local", %{"path" => "/mnt/backups/kiln"})

      assert Retention.prune_blocker(:env, [local], Rclone.place("/mnt/backups")) ==
               :destination_overlap

      assert Retention.prune_blocker(:env, [local], Rclone.place(":local:/mnt/backups")) ==
               nil
    end

    test "a stored destination: clear, or why not" do
      own = row("rclone", %{"remote_name" => "r2", "path" => "site"})
      config = stored_config(own)

      assert Retention.prune_blocker(config, [own], nil) == nil
      assert Retention.prune_blocker(config, [own], @env) == nil

      assert Retention.prune_blocker(config, [own], {:rclone, "r2", []}) == :env_overlap

      inner = row("rclone", %{"remote_name" => "r2", "path" => "site/inner"})
      assert Retention.prune_blocker(config, [own, inner], nil) == :destination_overlap

      # A plugin's row overlaps nothing that can be told.
      assert Retention.prune_blocker(config, [own, row("fake", %{})], nil) == nil

      fake = row("fake", %{})
      assert Retention.prune_blocker(stored_config(fake), [fake], nil) == nil
      assert Retention.prune_blocker(stored_config(fake), [fake], @env) == :env_overlap_unknown

      s3 = row("s3", @s3)
      assert Retention.prune_blocker(stored_config(s3), [s3], @env) == :env_overlap_unknown
    end

    test "a bucket of the same name on another host blocks both rows as a possible overlap " <>
           "(#3088)" do
      global =
        row("s3", %{@s3 | "endpoint" => "https://s3.amazonaws.com"} |> Map.put("prefix", "site"))

      regional =
        row(
          "s3",
          %{@s3 | "endpoint" => "https://s3.us-east-1.amazonaws.com"}
          |> Map.put("prefix", "site/a")
        )

      rows = [global, regional]

      for row <- rows do
        assert Retention.prune_blocker(stored_config(row), rows, nil) ==
                 :destination_overlap_possible
      end

      assert Retention.describe(:destination_overlap_possible) ==
               "another S3 backup destination uses a bucket of the same name; the app can't " <>
                 "tell whether it is the same store"

      # An exact overlap is still named as one.
      same_host = row("s3", Map.put(@s3, "prefix", "site"))
      inner = row("s3", Map.put(@s3, "prefix", "site/inner"))

      assert Retention.prune_blocker(stored_config(same_host), [same_host, inner, global], nil) ==
               :destination_overlap

      # A different bucket, or prefixes side by side, block nothing.
      other_bucket = row("s3", %{@s3 | "bucket" => "else"} |> Map.put("prefix", "site"))
      beside = row("s3", %{@s3 | "endpoint" => "https://other.test"} |> Map.put("prefix", "b"))

      assert Retention.prune_blocker(stored_config(global), [global, other_bucket, beside], nil) ==
               nil
    end

    # #3141: an endpoint that is a bucket's own name, stored before it was
    # refused, writes into that bucket under its bucket setting.
    test "an endpoint naming a bucket blocks, and is blocked by, its service endpoint form" do
      hosted =
        row("s3", %{@s3 | "endpoint" => "https://kiln.s3.amazonaws.com", "bucket" => "site"})

      path_style =
        row(
          "s3",
          %{@s3 | "endpoint" => "https://s3.amazonaws.com"} |> Map.put("prefix", "site/a")
        )

      rows = [hosted, path_style]

      # The path-style row pruned, the bucket-in-host row its alias, and back.
      assert Retention.prune_blocker(stored_config(path_style), rows, nil) == :destination_overlap
      assert Retention.prune_blocker(stored_config(hosted), rows, nil) == :destination_overlap

      # On another name of the store: a possible overlap.
      regional =
        row(
          "s3",
          %{@s3 | "endpoint" => "https://s3.eu-west-1.amazonaws.com"} |> Map.put("prefix", "site")
        )

      eu_hosted =
        row("s3", %{
          @s3
          | "endpoint" => "https://kiln.s3-eu-west-1.amazonaws.com",
            "bucket" => "site"
        })

      assert Retention.prune_blocker(stored_config(regional), [regional, eu_hosted], nil) ==
               :destination_overlap_possible

      # Beside it in the host's bucket: clear.
      beside =
        row("s3", %{@s3 | "endpoint" => "https://s3.amazonaws.com"} |> Map.put("prefix", "other"))

      assert Retention.prune_blocker(stored_config(beside), [hosted, beside], nil) == nil
    end

    test "a stored destination whose adapter can't list and delete" do
      Application.put_env(:kiln_cms, KilnCMS.Backups.Destination,
        extra_adapters: [KilnCMS.Test.BackupDestinations.Fake, Bare]
      )

      bare = row("bare_test", %{})
      assert Retention.prune_blocker(stored_config(bare), [bare], nil) == :unsupported
    end
  end

  # -- where the destination writes, checked again before anything is listed --

  describe "run_on_destination/3 and overlapping locations" do
    defp env_remote!(remote) do
      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :rclone_remote, remote)
      )
    end

    defp prune_env!(on?) do
      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :rclone_remote_prune, on?)
      )
    end

    defp rclone_config(settings) do
      id = Ecto.UUID.generate()
      %Config{id: id, key: "dest:" <> id, kind: "rclone", settings: settings, secrets: %{}}
    end

    test "a destination inside BACKUP_RCLONE_REMOTE is skipped, nothing listed", %{dir: dir} do
      env_remote!("r2:kiln")
      config = rclone_config(%{"remote_name" => "r2", "path" => "kiln/site"})

      assert {:error, :env_overlap = reason} = prune(dir, config)
      assert Retention.describe(reason) == "it overlaps BACKUP_RCLONE_REMOTE"
    end

    test "with BACKUP_RCLONE_REMOTE unset, a plugin's destination is pruned as before",
         %{dir: dir, key: key} do
      run!(@a, [key])
      run!(@b, [key])
      run!(@c, [key])
      config = fake(key, %{"entries" => listed(@a) ++ listed(@b) ++ listed(@c)})
      env_remote!(nil)

      assert {:ok, %{deleted: [_ | _]}} = prune(dir, config)
    end

    test "a plugin's destination, whose location can't be told, is skipped while " <>
           "BACKUP_RCLONE_REMOTE is set",
         %{dir: dir, key: key} do
      run!(@a, [key])
      run!(@b, [key])
      config = fake(key, %{"entries" => listed(@a) ++ listed(@b)})
      env_remote!("r2:kiln")

      assert {:error, :env_overlap_unknown = reason} = prune(dir, config)
      assert Retention.describe(reason) == "can't confirm it doesn't overlap BACKUP_RCLONE_REMOTE"
      refute_received {:fake_destination, :list, _, _}
      assert deletes() == []
    end

    test "an S3 destination is skipped while BACKUP_RCLONE_REMOTE is set: a remote may name " <>
           "the same bucket (#2221)",
         %{dir: dir} do
      env_remote!("r2:kiln")
      id = Ecto.UUID.generate()

      config = %Config{
        id: id,
        key: "dest:" <> id,
        kind: "s3",
        settings: %{"endpoint" => "https://s3.test", "region" => "auto", "bucket" => "kiln"},
        secrets: %{}
      }

      assert {:error, :env_overlap_unknown} = prune(dir, config)
    end

    @tag :tmp_dir
    test "a destination overlapping another stored one is skipped; its own row is not an overlap",
         %{dir: dir, tmp_dir: tmp_dir} do
      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :local_destination_roots, [
          tmp_dir
        ])
      )

      path = Path.join(tmp_dir, "site")
      File.mkdir_p!(path)

      row =
        Backups.create_backup_destination!(
          %{name: "Disk", kind: "local", settings: %{"path" => path}},
          actor: BackupSchedules.platform_admin()
        )

      # A row saved before the other existed, or by a release without the
      # check: inside the stored one.
      id = Ecto.UUID.generate()

      inner = %Config{
        id: id,
        key: "dest:" <> id,
        kind: "local",
        settings: %{"path" => Path.join(path, "inner")},
        secrets: %{}
      }

      assert {:error, :destination_overlap = reason} = prune(dir, inner)
      assert Retention.describe(reason) == "it overlaps another backup destination"

      own = %Config{
        id: row.id,
        key: "dest:" <> row.id,
        kind: "local",
        settings: %{"path" => path},
        secrets: %{}
      }

      assert {:ok, %{deleted: []}} = prune(dir, own)
    end

    # #3088: one bucket name reached through two hosts. The pass is refused
    # before anything is listed, with the reason the notice and log quote.
    test "an S3 destination whose bucket another S3 destination names on another host is skipped",
         %{dir: dir} do
      s3 = fn endpoint ->
        Backups.create_backup_destination!(
          %{
            name: "Bucket #{System.unique_integer([:positive])}",
            kind: "s3",
            settings: %{
              "endpoint" => endpoint,
              "region" => "us-east-1",
              "bucket" => "kiln",
              "prefix" => "site"
            },
            secrets: %{"access_key_id" => "AKIDTEST", "secret_access_key" => "s3-secret-test"}
          },
          actor: BackupSchedules.platform_admin()
        )
      end

      global = s3.("https://s3.amazonaws.com")
      _regional = s3.("https://s3.us-east-1.amazonaws.com")

      {:ok, config} = KilnCMS.Backups.DestinationConfig.to_config(global)
      assert {:error, :destination_overlap_possible = reason} = prune(dir, config)

      assert Retention.describe(reason) =~ "same name"
    end
  end

  # -- two SFTP servers told apart by their host keys (#3200) ------------------

  describe "prune_blocker/3: SFTP rows told apart by their trusted host keys (#3200)" do
    @ed "ssh-ed25519"
    @fp_a "SHA256:" <> String.duplicate("A", 43)
    @fp_b "SHA256:" <> String.duplicate("B", 43)

    defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds)

    # A row on `host` at `path` trusting `key` (`{type, fingerprint}` or
    # nil) since `:trusted` seconds ago, whose last Test (`:tested`
    # seconds ago, or nil for none) passed unless `ok: false`, verifying
    # `:fingerprint` (the trusted one by default; nil as a Test recorded
    # before #3427), and that last refused a contact `:refused` seconds ago.
    defp sftp_row(host, path, key, opts \\ []) do
      host_key =
        with {type, fingerprint} <- key do
          %{
            "algorithm" => type,
            "fingerprint" => fingerprint,
            "trusted_at" => DateTime.to_iso8601(ago(Keyword.get(opts, :trusted, 3600)))
          }
        end

      tested = Keyword.get(opts, :tested, 60)

      %{
        id: Ecto.UUID.generate(),
        kind: "sftp",
        settings: %{
          "host" => host,
          "port" => 22,
          "username" => Keyword.get(opts, :user, "kiln"),
          "path" => path
        },
        host_key: host_key,
        last_test_ok: if(tested, do: Keyword.get(opts, :ok, true)),
        last_tested_at: if(tested, do: ago(tested)),
        last_test_fingerprint: Keyword.get(opts, :fingerprint, tested_key(key, tested, opts)),
        host_key_refused_at: if(refused = opts[:refused], do: ago(refused))
      }
    end

    # What a passing Test records: the fingerprint it connected under.
    defp tested_key({_type, fingerprint}, tested, opts) when not is_nil(tested),
      do: if(Keyword.get(opts, :ok, true), do: fingerprint)

    defp tested_key(_key, _tested, _opts), do: nil

    defp blockers(rows),
      do: Enum.map(rows, &Retention.prune_blocker(stored_config(&1), rows, nil))

    @blocked [:destination_overlap_possible_sftp, :destination_overlap_possible_sftp]

    test "different trusted servers, each tested since both were trusted, both prune" do
      rows = [
        sftp_row("nas-a.test", "/backups", {@ed, @fp_a}),
        sftp_row("nas-b.test", "/backups", {@ed, @fp_b})
      ]

      assert blockers(rows) == [nil, nil]

      # Nested, not equal, too.
      [a, b] = rows
      inner = %{b | settings: %{b.settings | "path" => "/backups/site"}}
      assert blockers([a, inner]) == [nil, nil]
    end

    test "one server by name and by IP (the same fingerprint) stays blocked" do
      rows = [
        sftp_row("nas.test", "/backups", {@ed, @fp_a}),
        sftp_row("10.0.0.5", "/backups", {@ed, @fp_a})
      ]

      assert blockers(rows) == @blocked
    end

    test "a key not yet trusted on either side keeps the broad rule" do
      assert blockers([
               sftp_row("nas-a.test", "/backups", {@ed, @fp_a}),
               sftp_row("nas-b.test", "/backups", nil)
             ]) == @blocked

      assert blockers([
               sftp_row("nas-a.test", "/backups", nil),
               sftp_row("nas-b.test", "/backups", nil)
             ]) == @blocked
    end

    test "keys of different types stay blocked: one server holds an ed25519 and an RSA key" do
      assert blockers([
               sftp_row("nas.test", "/backups", {@ed, @fp_a}),
               sftp_row("10.0.0.5", "/backups", {"ssh-rsa", @fp_b})
             ]) == @blocked
    end

    test "a disabled row on a reinstalled server, never tested since, stays blocked" do
      # A trusted K1 and was disabled; it last passed a Test before the NAS
      # was reinstalled (K2). B was added on the same NAS by IP, trusting K2,
      # and tested. A has not connected since B's trust.
      a = sftp_row("nas.lan", "/backups", {@ed, @fp_a}, trusted: 86_400 * 30, tested: 86_400 * 20)
      b = sftp_row("192.168.1.10", "/backups/kiln", {@ed, @fp_b}, trusted: 3600, tested: 60)
      a = Map.put(a, :enabled, false)

      assert blockers([a, b]) == @blocked

      # Never tested at all: blocked too.
      assert blockers([%{a | last_test_ok: nil, last_tested_at: nil}, b]) == @blocked
    end

    test "a rotation: A trusted again after B's last Test, blocked" do
      # One NAS rotated its key; A was re-trusted with the new one (and
      # passed), B still holds the old and was last tested before that.
      a = sftp_row("nas.test", "/backups", {@ed, @fp_a}, trusted: 600, tested: 60)
      b = sftp_row("10.0.0.5", "/backups", {@ed, @fp_b}, trusted: 86_400, tested: 3600)

      assert blockers([a, b]) == @blocked
    end

    test "a failed last Test, even after both trusts, keeps the pair blocked" do
      a = sftp_row("nas-a.test", "/backups", {@ed, @fp_a})
      b = sftp_row("nas-b.test", "/backups", {@ed, @fp_b}, ok: false)

      assert blockers([a, b]) == @blocked
    end

    test "a Test before its own trust doesn't count" do
      a = sftp_row("nas-a.test", "/backups", {@ed, @fp_a}, trusted: 600, tested: 900)
      b = sftp_row("nas-b.test", "/backups", {@ed, @fp_b}, trusted: 3600, tested: 60)

      assert blockers([a, b]) == @blocked
    end

    test "an unreadable trust time proves nothing" do
      [a, b] = [
        sftp_row("nas-a.test", "/backups", {@ed, @fp_a}),
        sftp_row("nas-b.test", "/backups", {@ed, @fp_b})
      ]

      b = %{b | host_key: %{b.host_key | "trusted_at" => "yesterday"}}
      assert blockers([a, b]) == @blocked
    end

    test "a subject with no row of its own in rows is never proven" do
      a = sftp_row("nas-a.test", "/backups", {@ed, @fp_a})
      b = sftp_row("nas-b.test", "/backups", {@ed, @fp_b})

      assert Retention.prune_blocker(stored_config(a), [b], nil) ==
               :destination_overlap_possible_sftp

      assert Retention.prune_blocker(stored_config(a), [a, b], nil) == nil
    end

    test "the same host, port and login, nested, is still an exact overlap" do
      assert blockers([
               sftp_row("nas.test", "/backups", {@ed, @fp_a}),
               sftp_row("nas.test", "/backups/site", {@ed, @fp_b})
             ]) == [:destination_overlap, :destination_overlap]
    end

    test "the reason's text says how to clear it" do
      assert Retention.describe(:destination_overlap_possible_sftp) =~
               "each has passed a Test of its trusted key since the later of the two was " <>
                 "trusted, and since either last refused a contact"
    end
  end

  # -- the key a Test verified, and a refused contact (#3427) -----------------

  describe "prune_blocker/3: the key a Test verified and a refused contact (#3427)" do
    # `sftp_row/4`, `blockers/1`, `cleared/1`, `@ed`, `@fp_a`, `@fp_b` and
    # `@blocked` are the blocks' above.
    @timeout_s div(Backups.destination_test_timeout(), 1000)

    test "a Test that verified another key than the trusted one proves nothing" do
      # A's last Test ran under the key A trusted before its re-trust; it
      # began after B's trust, but never saw A's current key.
      a = sftp_row("nas-a.test", "/backups", {@ed, @fp_a}, trusted: 600, tested: 60)
      b = sftp_row("nas-b.test", "/backups", {@ed, @fp_b}, trusted: 3600, tested: 60)

      assert blockers([a, b]) == [nil, nil]

      other = "SHA256:" <> String.duplicate("D", 43)
      assert blockers([%{a | last_test_fingerprint: other}, b]) == @blocked
      # The other row's key, too: a fingerprint must be the row's own.
      assert blockers([%{a | last_test_fingerprint: @fp_b}, b]) == @blocked
      # A Test began after both trusts is no excuse, even far after.
      a = sftp_row("nas-a.test", "/backups", {@ed, @fp_a}, trusted: 86_400, tested: 60)
      assert blockers([%{a | last_test_fingerprint: other}, b]) == @blocked
    end

    test "a Test recorded before fingerprints were (nil) proves the key more than one Test timeout after the later trust" do
      a = sftp_row("nas-a.test", "/backups", {@ed, @fp_a}, trusted: 3600, fingerprint: nil)
      b = sftp_row("nas-b.test", "/backups", {@ed, @fp_b}, trusted: 3600)

      # Stamped long after the later trust.
      assert blockers([a, b]) == [nil, nil]

      # Stamped within one timeout of it: it may have begun before.
      within = ago(3600 - div(@timeout_s, 2))
      assert blockers([%{a | last_tested_at: within}, b]) == @blocked

      just_past = ago(3600 - @timeout_s - 5)
      assert blockers([%{a | last_tested_at: just_past}, b]) == [nil, nil]

      # Both rows recorded before #3427.
      assert blockers([a, %{b | last_test_fingerprint: nil}]) == [nil, nil]
    end

    test "a refused contact after both Tests blocks the pair, and a Test would clear it" do
      a = sftp_row("nas-a.test", "/backups", {@ed, @fp_a}, trusted: 3600, tested: 600)

      b =
        sftp_row("nas-b.test", "/backups", {@ed, @fp_b}, trusted: 3600, tested: 600, refused: 60)

      assert blockers([a, b]) == @blocked
      assert cleared([a, b]) == [true, true]

      # The refusal on either row counts for both.
      assert blockers([
               %{a | host_key_refused_at: b.host_key_refused_at},
               %{b | host_key_refused_at: nil}
             ]) ==
               @blocked
    end

    test "a refused contact before the later trust or the Tests doesn't block" do
      # Refused, then re-trusted and tested.
      a = sftp_row("nas-a.test", "/backups", {@ed, @fp_a}, trusted: 600, tested: 60, refused: 900)
      b = sftp_row("nas-b.test", "/backups", {@ed, @fp_b}, trusted: 3600, tested: 60)
      assert blockers([a, b]) == [nil, nil]

      # Refused after the trusts, before both passing Tests.
      a =
        sftp_row("nas-a.test", "/backups", {@ed, @fp_a}, trusted: 3600, tested: 60, refused: 600)

      assert blockers([a, b]) == [nil, nil]
    end

    test "passing Tests of both rows after a refusal unblock the pair" do
      a = sftp_row("nas-a.test", "/backups", {@ed, @fp_a}, trusted: 3600, tested: 600)

      b =
        sftp_row("nas-b.test", "/backups", {@ed, @fp_b}, trusted: 3600, tested: 600, refused: 300)

      assert blockers([a, b]) == @blocked

      now = DateTime.utc_now()
      b_tested = %{b | last_tested_at: now}
      # One Test is not enough: A's last Test is older than the refusal.
      assert blockers([a, b_tested]) == @blocked
      assert blockers([%{a | last_tested_at: now}, b_tested]) == [nil, nil]
    end

    test "a nil fingerprint within one timeout of a refusal doesn't prove either" do
      a =
        sftp_row("nas-a.test", "/backups", {@ed, @fp_a},
          trusted: 3600,
          tested: 600 - div(@timeout_s, 2),
          fingerprint: nil
        )

      b =
        sftp_row("nas-b.test", "/backups", {@ed, @fp_b}, trusted: 3600, tested: 60, refused: 600)

      assert blockers([a, b]) == @blocked
    end
  end

  # -- whether a Test would clear the SFTP blocker (#3428) ---------------------

  describe "cleared_by_test?/3 (#3428)" do
    # `sftp_row/4`, `blockers/1`, `@ed`, `@fp_a`, `@fp_b` and `@blocked` are
    # the #3200 block's above.
    @fp_c "SHA256:" <> String.duplicate("C", 43)

    defp cleared(rows),
      do: Enum.map(rows, &Retention.cleared_by_test?(stored_config(&1), rows, nil))

    # A trusted after B's last Test: only the Tests are missing.
    defp untested_pair do
      [
        sftp_row("nas-a.test", "/backups", {@ed, @fp_a}, trusted: 600, tested: 900),
        sftp_row("nas-b.test", "/backups", {@ed, @fp_b}, trusted: 3600, tested: 1800)
      ]
    end

    test "trusted keys of one type that differ, not tested since: a Test would clear both" do
      rows = untested_pair()

      assert blockers(rows) == @blocked
      assert cleared(rows) == [true, true]

      # Never tested at all, the same.
      untested = Enum.map(rows, &%{&1 | last_test_ok: nil, last_tested_at: nil})
      assert cleared(untested) == [true, true]
    end

    test "after both Tests pass the pair prunes, and no hint is left" do
      [a, b] = untested_pair()
      now = DateTime.utc_now()

      rows = [
        %{a | last_test_ok: true, last_tested_at: now},
        %{b | last_test_ok: true, last_tested_at: now}
      ]

      assert blockers(rows) == [nil, nil]
      assert cleared(rows) == [false, false]
    end

    test "one fingerprint on both: no Test tells them apart" do
      rows = [
        sftp_row("nas.test", "/backups", {@ed, @fp_a}, tested: nil),
        sftp_row("10.0.0.5", "/backups", {@ed, @fp_a}, tested: nil)
      ]

      assert blockers(rows) == @blocked
      assert cleared(rows) == [false, false]
    end

    test "a key not yet trusted: false" do
      rows = [
        sftp_row("nas-a.test", "/backups", {@ed, @fp_a}, tested: nil),
        sftp_row("nas-b.test", "/backups", nil, tested: nil)
      ]

      assert blockers(rows) == @blocked
      assert cleared(rows) == [false, false]
    end

    test "keys of different types: false" do
      rows = [
        sftp_row("nas.test", "/backups", {@ed, @fp_a}, tested: nil),
        sftp_row("10.0.0.5", "/backups", {"ssh-rsa", @fp_b}, tested: nil)
      ]

      assert blockers(rows) == @blocked
      assert cleared(rows) == [false, false]
    end

    test "an unreadable trust time: false" do
      [a, b] = untested_pair()
      b = %{b | host_key: %{b.host_key | "trusted_at" => "yesterday"}}

      assert cleared([a, b]) == [false, false]
    end

    test "three rows: one partner a Test would clear and one it can't, false" do
      # B differs from A and only needs the Tests; C shares A's fingerprint,
      # which no Test changes. A stays blocked whatever is tested.
      [a, b] = untested_pair()
      c = sftp_row("10.0.0.5", "/backups", {@ed, @fp_a}, trusted: 600, tested: nil)
      rows = [a, b, c]

      assert blockers(rows) == [
               :destination_overlap_possible_sftp,
               :destination_overlap_possible_sftp,
               :destination_overlap_possible_sftp
             ]

      [cleared_a, _b, cleared_c] = cleared(rows)
      refute cleared_a
      refute cleared_c
    end

    test "three rows all told apart by key, not tested since: true for each" do
      [a, b] = untested_pair()
      c = sftp_row("nas-c.test", "/backups", {@ed, @fp_c}, trusted: 600, tested: nil)

      assert cleared([a, b, c]) == [true, true, true]
    end

    test "an exact overlap or any other blocker: false" do
      rows = [
        sftp_row("nas.test", "/backups", {@ed, @fp_a}, trusted: 600, tested: nil),
        sftp_row("nas.test", "/backups/site", {@ed, @fp_b}, trusted: 600, tested: nil)
      ]

      assert blockers(rows) == [:destination_overlap, :destination_overlap]
      assert cleared(rows) == [false, false]

      [a, b] = untested_pair()
      env = {:rclone, "r2", ["kiln"]}
      refute Retention.cleared_by_test?(stored_config(a), [a, b], env)
      refute Retention.cleared_by_test?(:env, [a, b], env)
    end

    test "prune_blocker/3 is unchanged by it: the subject with no row is never cleared" do
      [a, b] = untested_pair()

      assert Retention.prune_blocker(stored_config(a), [b], nil) ==
               :destination_overlap_possible_sftp

      refute Retention.cleared_by_test?(stored_config(a), [b], nil)
    end
  end

  describe "run_on_destination/3 on two SFTP servers at the same path (#3200)" do
    @describetag :tmp_dir

    setup do
      previous = Application.get_env(:kiln_cms, Sftp, [])
      Application.put_env(:kiln_cms, Sftp, Keyword.put(previous, :private_hosts, ["127.0.0.1"]))
      servers = [SftpServer.start!(), SftpServer.start!()]

      on_exit(fn ->
        Application.put_env(:kiln_cms, Sftp, previous)
        # A test may have stopped one already, to fail its Test.
        for server <- servers do
          try do
            SftpServer.stop(server)
          catch
            :exit, _already_stopped -> :ok
          end
        end
      end)

      %{servers: servers}
    end

    # A stored SFTP destination at `/backups` on `server`, trusting `key`.
    defp sftp_destination!(server, {type, fingerprint}) do
      admin = BackupSchedules.platform_admin()

      row =
        Backups.create_backup_destination!(
          %{
            name: "NAS #{System.unique_integer([:positive])}",
            kind: "sftp",
            enabled: false,
            settings: %{
              "host" => "127.0.0.1",
              "port" => server.port,
              "username" => SftpServer.user(),
              "path" => "/backups"
            },
            secrets: %{"password" => SftpServer.password()}
          },
          actor: admin
        )

      {:ok, row} =
        Backups.trust_backup_destination_host_key(
          row,
          type,
          fingerprint,
          :scanned,
          %{previous_fingerprint: nil, scanned_for: Sftp.Target.server(row.settings)},
          actor: admin
        )

      row
    end

    defp test!(row),
      do: Backups.test_destination(row.id, actor: BackupSchedules.platform_admin())

    defp config!(row) do
      {:ok, config} = DestinationConfig.to_config(row)
      %{config | secrets: %{"password" => SftpServer.password()}}
    end

    # The units of `stamps`, 400 days old, in `server`'s `/backups/db`.
    defp seed_sftp(server, stamps) do
      db = Path.join([server.root, "backups", "db"])
      File.mkdir_p!(db)
      old = @now - 400 * @day

      for stamp <- stamps, name <- dump_and_sidecar(stamp) do
        path = Path.join(db, name)
        File.write!(path, "x")
        File.touch!(path, old)
      end
    end

    defp remaining(server),
      do: Path.join([server.root, "backups", "db"]) |> File.ls!() |> Enum.sort()

    test "different trusted servers, each tested after both trusts, both prune", %{
      dir: dir,
      servers: [one, two]
    } do
      a = sftp_destination!(one, {one.type, one.fingerprint})
      b = sftp_destination!(two, {two.type, two.fingerprint})
      assert one.type == two.type
      refute one.fingerprint == two.fingerprint

      # Not tested yet: blocked.
      assert {:error, :destination_overlap_possible_sftp} = prune(dir, config!(a))

      assert {:ok, %{last_test_ok: true}} = test!(a)
      assert {:ok, %{last_test_ok: true}} = test!(b)

      run!(@a, ["dest:" <> a.id, "dest:" <> b.id])
      run!(@b, ["dest:" <> a.id, "dest:" <> b.id])
      run!(@c, ["dest:" <> a.id, "dest:" <> b.id], :failed)

      for {server, row} <- [{one, a}, {two, b}] do
        seed_sftp(server, [@a, @b, @c])
        assert {:ok, %{deleted: deleted}} = prune(dir, config!(row))
        assert Enum.sort(deleted) == Enum.sort(dump_and_sidecar(@a))
        assert remaining(server) == Enum.sort(dump_and_sidecar(@b) ++ dump_and_sidecar(@c))
      end
    end

    test "one key trusted for both (one server under two ports) is skipped", %{
      dir: dir,
      servers: [one, two]
    } do
      a = sftp_destination!(one, {one.type, one.fingerprint})
      b = sftp_destination!(two, {one.type, one.fingerprint})
      assert {:ok, %{last_test_ok: true}} = test!(a)
      # B's server offers another key than the one B trusts: its Test fails.
      assert {:ok, %{last_test_ok: false}} = test!(b)

      run!(@a, ["dest:" <> a.id, "dest:" <> b.id])
      run!(@b, ["dest:" <> a.id, "dest:" <> b.id])
      seed_sftp(one, [@a, @b])

      for row <- [a, b] do
        assert {:error, :destination_overlap_possible_sftp} = prune(dir, config!(row))
      end

      assert remaining(one) == Enum.sort(dump_and_sidecar(@a) ++ dump_and_sidecar(@b))
    end

    test "a failed Test after both trusts skips both", %{dir: dir, servers: [one, two]} do
      a = sftp_destination!(one, {one.type, one.fingerprint})
      b = sftp_destination!(two, {two.type, two.fingerprint})
      assert {:ok, %{last_test_ok: true}} = test!(a)
      assert {:ok, %{last_test_ok: true}} = test!(b)

      # B's server goes away: its next Test fails.
      SftpServer.stop(two)
      assert {:ok, %{last_test_ok: false}} = test!(b)

      run!(@a, ["dest:" <> a.id, "dest:" <> b.id])
      run!(@b, ["dest:" <> a.id, "dest:" <> b.id])
      seed_sftp(one, [@a, @b])

      assert {:error, :destination_overlap_possible_sftp} = prune(dir, config!(a))
      assert remaining(one) == Enum.sort(dump_and_sidecar(@a) ++ dump_and_sidecar(@b))
    end

    test "a contact refused for another key skips both until each passes a Test again (#3427)",
         %{dir: dir, servers: [one, two]} do
      a = sftp_destination!(one, {one.type, one.fingerprint})
      b = sftp_destination!(two, {two.type, two.fingerprint})
      assert {:ok, %{last_test_ok: true, last_test_fingerprint: fp_a}} = test!(a)
      assert {:ok, %{last_test_ok: true, last_test_fingerprint: fp_b}} = test!(b)
      assert {fp_a, fp_b} == {one.fingerprint, two.fingerprint}

      run!(@a, ["dest:" <> a.id, "dest:" <> b.id])
      run!(@b, ["dest:" <> a.id, "dest:" <> b.id])

      # Something else answers on B's address, with a key of its own.
      SftpServer.stop(two)
      swapped = SftpServer.start!(port: two.port)
      on_exit(fn -> stop_quietly(swapped) end)
      seed_sftp(swapped, [@a, @b])

      # B's pass meets the other key: refused, and stamped on B.
      assert {:error, reason} = prune(dir, config!(b))
      refute reason == :destination_overlap_possible_sftp
      assert %{host_key_refused_at: %DateTime{}} = reload(b)

      # A, proven a minute ago, is no longer.
      seed_sftp(one, [@a, @b])
      assert {:error, :destination_overlap_possible_sftp} = prune(dir, config!(a))
      assert remaining(one) == Enum.sort(dump_and_sidecar(@a) ++ dump_and_sidecar(@b))

      # B's own server is back; one Test isn't enough, both are.
      stop_quietly(swapped)
      restored = SftpServer.start!(port: two.port, host_key: two.host_key)
      on_exit(fn -> stop_quietly(restored) end)
      seed_sftp(restored, [@a, @b])

      assert {:ok, %{last_test_ok: true}} = test!(b)
      assert {:error, :destination_overlap_possible_sftp} = prune(dir, config!(a))

      assert {:ok, %{last_test_ok: true}} = test!(a)

      for {server, row} <- [{one, a}, {restored, b}] do
        assert {:ok, %{deleted: deleted}} = prune(dir, config!(row))
        assert Enum.sort(deleted) == Enum.sort(dump_and_sidecar(@a))
        assert remaining(server) == Enum.sort(dump_and_sidecar(@b))
      end
    end

    test "a refusal whose stamp couldn't be written blocks the pair all the same (#3767)",
         %{dir: dir, servers: [one, two]} do
      PendingRefusals.clear()
      on_exit(&PendingRefusals.clear/0)

      a = sftp_destination!(one, {one.type, one.fingerprint})
      b = sftp_destination!(two, {two.type, two.fingerprint})
      assert {:ok, %{last_test_ok: true}} = test!(a)
      assert {:ok, %{last_test_ok: true}} = test!(b)

      run!(@a, ["dest:" <> a.id, "dest:" <> b.id])
      run!(@b, ["dest:" <> a.id, "dest:" <> b.id])
      seed_sftp(one, [@a, @b])
      whole = Enum.sort(dump_and_sidecar(@a) ++ dump_and_sidecar(@b))

      # B is refused, and the row can't be told.
      Backups.with_actor(nil, fn -> HostKeyAlert.refused(b.id, two.fingerprint) end)
      assert reload(b).host_key_refused_at == nil
      assert [{_id, _fingerprint, at}] = PendingRefusals.all()

      # The tab and a dry run already count it, and write nothing.
      rows = [reload(a), reload(b)]

      assert [:blocked, :blocked] =
               rows
               |> Enum.map(&%{&1 | enabled: true, prune: true})
               |> Retention.prune_states(env: nil, env_location: nil)
               |> Enum.map(& &1.state)

      assert Retention.cleared_by_test?(config!(a), rows, nil)

      assert {:error, :destination_overlap_possible_sftp} =
               prune(dir, config!(a), dry_run: true)

      assert reload(b).host_key_refused_at == nil
      assert [_still_kept] = PendingRefusals.all()

      # While it still can't be written, nothing is pruned, and it says why.
      assert {:error, {:record_refusals, _kind} = reason} =
               Backups.with_actor(nil, fn -> prune(dir, config!(a)) end)

      assert Retention.describe(reason) =~ "refused for another host key"
      assert remaining(one) == whole

      # Once it can, A's next pass stamps B first, and is blocked by it.
      assert {:error, :destination_overlap_possible_sftp} = prune(dir, config!(a))
      assert reload(b).host_key_refused_at == at
      assert remaining(one) == whole
      assert PendingRefusals.all() == []
    end

    defp reload(row),
      do: Backups.get_backup_destination!(row.id, actor: BackupSchedules.platform_admin())

    defp stop_quietly(server) do
      SftpServer.stop(server)
    catch
      :exit, _already_stopped -> :ok
    end
  end

  # -- after a real backup -----------------------------------------------------

  describe "run_on_destination/3 on an SFTP base path with non-ASCII folders (#3765)" do
    @describetag :tmp_dir

    @accented "/volume1/Sauvegardes Société/kiln"

    setup do
      previous = Application.get_env(:kiln_cms, Sftp, [])
      Application.put_env(:kiln_cms, Sftp, Keyword.put(previous, :private_hosts, ["127.0.0.1"]))
      server = SftpServer.start!(exact_names: true)

      on_exit(fn ->
        Application.put_env(:kiln_cms, Sftp, previous)
        SftpServer.stop(server)
      end)

      # The folder as macOS or a NAS made it: decomposed, where the path is
      # stored composed.
      nfd = :unicode.characters_to_nfd_binary("Sauvegardes Société")
      db = Path.join([server.root, "volume1", nfd, "kiln", "db"])
      File.mkdir_p!(db)

      config = %Config{
        id: nil,
        key: "dest:" <> Ecto.UUID.generate(),
        kind: "sftp",
        settings: %{
          "host" => "127.0.0.1",
          "port" => server.port,
          "username" => SftpServer.user(),
          "path" => @accented,
          Sftp.algorithm_key() => server.type,
          Sftp.fingerprint_key() => server.fingerprint
        },
        secrets: %{"password" => SftpServer.password()}
      }

      %{server: server, db: db, nfd: nfd, config: config}
    end

    # `count` old units on the server, each sent by this backup directory,
    # plus the newest, which every pass keeps.
    defp seed_accented(db, key, count) do
      stamps = for n <- 1..(count + 1), do: "202001#{String.pad_leading("#{n}", 2, "0")}-000000"
      old = @now - 400 * @day

      for stamp <- stamps do
        run!(stamp, [key])

        for name <- dump_and_sidecar(stamp) do
          File.write!(Path.join(db, name), "x")
          File.touch!(Path.join(db, name), old)
        end
      end

      stamps
    end

    # What the server was asked about the base's folders since the last call:
    # `{stats, listings of a base folder}`.
    defp base_lookups(server) do
      {length(drain(:sftp_stat)),
       :sftp_list |> drain() |> Enum.count(&(&1 == physical(server.root) <> "/volume1"))}
    end

    defp drain(tag) do
      receive do
        {^tag, path} -> [path | drain(tag)]
      after
        0 -> []
      end
    end

    defp physical(dir) do
      {path, 0} = System.cmd("pwd", ["-P"], cd: dir)
      String.trim_trailing(path, "\n")
    end

    test "a pass resolves the base once, whether it prunes one unit or six", %{
      dir: dir,
      server: server,
      db: db,
      config: config
    } do
      [one, _newest] = seed_accented(db, config.key, 1)
      _seeding = base_lookups(server)

      # Not an absolute number: a stat of a spelling that is not there
      # reaches the test server's counter on macOS and not on Linux.
      assert {:ok, %{units: 1, stopped: nil}} = prune(dir, config)
      assert {stats, 1} = for_one = base_lookups(server)
      assert stats > 0
      refute File.exists?(Path.join(db, "kiln-db-#{one}.dump"))

      # Six more old units (the last pass's newest is now one of them).
      stamps = for n <- 10..15, do: "202002#{n}-000000"

      for stamp <- stamps do
        run!(stamp, [config.key])

        for name <- dump_and_sidecar(stamp) do
          File.write!(Path.join(db, name), "x")
          File.touch!(Path.join(db, name), @now - 400 * @day)
        end
      end

      assert {:ok, %{units: 6, deleted: deleted, stopped: nil}} = prune(dir, config)
      assert length(deleted) == 12
      assert base_lookups(server) == for_one

      # All from the folder as the server spells it; no twin was made.
      assert File.ls!(db) |> Enum.sort() == dump_and_sidecar(List.last(stamps)) |> Enum.sort()
      assert length(SftpServer.raw_names(Path.join(server.root, "volume1"))) == 1
    end

    test "a folder renamed between passes is still found and pruned", %{
      dir: dir,
      server: server,
      db: db,
      nfd: nfd,
      config: config
    } do
      [first, second, _newest] = seed_accented(db, config.key, 2)

      # Only the first unit is old enough for the first pass.
      for name <- dump_and_sidecar(second), do: File.touch!(Path.join(db, name), @now)
      assert {:ok, %{units: 1, stopped: nil}} = prune(dir, config)

      key = config.key
      assert [%{destinations: %{^key => %{"status" => "pruned"}}} | _] = stored(first).artifacts

      volume = Path.join(server.root, "volume1")
      File.rename!(Path.join(volume, nfd), Path.join(volume, "moving"))
      File.rename!(Path.join(volume, "moving"), Path.join(volume, "Sauvegardes Société"))
      assert SftpServer.raw_names(volume) == ["Sauvegardes Société"]

      assert {:ok, %{units: 1, deleted: deleted, stopped: nil}} =
               prune(dir, config, now: @now + 30 * @day)

      assert Enum.sort(deleted) == Enum.sort(dump_and_sidecar(second))
      refute File.exists?(Path.join([volume, "Sauvegardes Société", "kiln", "db", hd(deleted)]))
      assert SftpServer.raw_names(volume) == ["Sauvegardes Société"]
    end

    test "a base that is gone is a skipped pass, never 'nothing to prune' marked as pruned", %{
      dir: dir,
      server: server,
      db: db,
      nfd: nfd,
      config: config
    } do
      [first, _newest] = seed_accented(db, config.key, 1)
      volume = Path.join(server.root, "volume1")
      File.rename!(Path.join(volume, nfd), Path.join(volume, "unmounted"))

      # Nothing is listed there, so nothing is deleted or marked.
      assert {:ok, %{deleted: [], units: 0}} = prune(dir, config)

      assert stored(first).artifacts |> hd() |> get_in([Access.key(:destinations), config.key]) ==
               %{"status" => "ok"}
    end
  end

  describe "run_on_destination/3 on an S3 bucket that keeps versions (#3918)" do
    alias KilnCMS.Test.FakeS3

    # The fake store stamps every object 2026-11-17: a pass well after it.
    @later DateTime.to_unix(~U[2027-06-01 12:00:00Z])

    setup %{key: key} do
      config = %Config{
        id: nil,
        key: key,
        kind: "s3",
        settings: %{
          "endpoint" => "https://s3.test",
          "region" => "us-east-1",
          "bucket" => "kiln-backups",
          "prefix" => "site/a",
          "path_style" => true
        },
        secrets: %{"access_key_id" => "AKIDTESTKEY123", "secret_access_key" => "s3-secret-test"}
      }

      %{config: config}
    end

    defp object(name), do: "site/a/db/" <> name

    # Each unit sent twice, so every file has an older version; @c is the
    # newest and stays.
    defp seed_s3(store, key, stamps \\ [@a, @f, @b, @c]) do
      for stamp <- stamps do
        run!(stamp, [key])

        for name <- dump_and_sidecar(stamp),
            body <- ["first", "again"],
            do: FakeS3.put_object(store, object(name), body)
      end

      :ok
    end

    defp status(stamp, key),
      do: stored(stamp).artifacts |> hd() |> get_in([Access.key(:destinations), key, "status"])

    defp left(store, stamp),
      do: for(name <- dump_and_sidecar(stamp), do: length(FakeS3.versions(store, object(name))))

    test "a listing without one file's Size deletes nothing", %{dir: dir, config: config} do
      store = FakeS3.start()
      seed_s3(store, config.key)

      body =
        ~s(<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">) <>
          "<IsTruncated>false</IsTruncated>" <>
          for name <- dump_and_sidecar(@a) ++ dump_and_sidecar(@c), into: "" do
            size = if name == hd(dump_and_sidecar(@a)), do: "", else: "<Size>5</Size>"

            "<Contents><Key>#{object(name)}</Key>" <>
              "<LastModified>2026-11-17T10:00:00.000Z</LastModified>#{size}</Contents>"
          end <> "</ListBucketResult>"

      FakeS3.inject(store, :list_objects, {:raw, 200, body}, times: :infinity)

      assert {:error, {:list, {:permanent, message}}} = prune(dir, config, now: @later)
      assert message =~ "doesn't tell the size of db/"
      assert FakeS3.count(store, :delete_object) == 0
      assert FakeS3.count(store, :delete_version) == 0
    end

    test "the versions of the units it deletes go with them; the units it keeps are untouched", %{
      dir: dir,
      config: config
    } do
      store = FakeS3.start(versioning: true)
      seed_s3(store, config.key)

      assert {:ok, result} = prune(dir, config, now: @later)

      assert %{units: 3, store_kept: [], versions_remain: [], stopped: nil} = result
      assert length(result.deleted) == 6

      for stamp <- [@a, @f, @b] do
        assert left(store, stamp) == [0, 0]
        assert status(stamp, config.key) == "pruned"
      end

      assert left(store, @c) == [2, 2]
      assert status(@c, config.key) == "ok"
      assert FakeS3.count(store, :delete_object) == 0
      refute Enum.any?(FakeS3.header_names(store), &String.contains?(&1, "bypass"))

      # A second pass finds nothing old there.
      assert {:ok, %{deleted: [], units: 0}} = prune(dir, config, now: @later)
    end

    test "a locked unit is kept, not deleted and not a failure; the pass goes on, and takes " <>
           "it once the lock ends",
         %{dir: dir, config: config} do
      store = FakeS3.start(versioning: true)
      seed_s3(store, config.key)
      [dump, sidecar] = dump_and_sidecar(@f)
      FakeS3.lock(store, object(dump))

      assert {:ok, result} = prune(dir, config, now: @later)

      assert %{units: 2, stopped: nil, versions_remain: []} = result

      assert result.store_kept == [
               %{stamp: @f, kind: :db, name: dump, reason: :locked_or_refused, removed: 0}
             ]

      # The locked file is whole and still listed; its sidecar was not
      # touched; nothing of the unit is marked pruned; no marker was added.
      assert left(store, @f) == [2, 2]
      refute dump in result.deleted
      refute sidecar in result.deleted
      assert status(@f, config.key) == "ok"
      assert FakeS3.count(store, :delete_object) == 0

      # The units after it in the plan went all the same.
      assert left(store, @a) == [0, 0]
      assert left(store, @b) == [0, 0]

      assert [line] = KilnCMS.Backups.Steps.store_lines("Bucket", result)
      assert line =~ "left 1 old backup(s) the store would not delete: db #{@f}"
      assert line =~ "Object Lock"
      assert line =~ "were not counted as deleted"

      assert KilnCMS.Backups.Steps.removed_text(result) ==
               "removed 4 file(s) from 2 backup(s)"

      FakeS3.unlock(store, object(dump))

      assert {:ok, %{units: 1, store_kept: [], deleted: deleted}} =
               prune(dir, config, now: @later)

      assert Enum.sort(deleted) == Enum.sort([dump, sidecar])
      assert left(store, @f) == [0, 0]
      assert status(@f, config.key) == "pruned"
    end

    test "a unit kept part-way is counted in part, never as a whole backup", %{
      dir: dir,
      config: config
    } do
      store = FakeS3.start(versioning: true)
      seed_s3(store, config.key, [@a, @c])
      [dump, sidecar] = dump_and_sidecar(@a)
      FakeS3.lock(store, object(sidecar))

      assert {:ok, result} = prune(dir, config, now: @later)

      assert %{units: 0, deleted: [^dump], stopped: nil} = result
      assert [%{stamp: @a, name: ^sidecar, removed: 1}] = result.store_kept
      assert left(store, @a) == [0, 2]

      assert KilnCMS.Backups.Steps.removed_text(result) ==
               "removed 1 file(s): 0 backup(s) in full, 1 in part"
    end

    test "a key that may not list versions: deleted as before, and the pass says versions remain",
         %{dir: dir, config: config} do
      store = FakeS3.start(versioning: true)
      seed_s3(store, config.key)
      FakeS3.inject(store, :list_versions, {:error, 403, "AccessDenied"}, times: :infinity)

      assert {:ok, result} = prune(dir, config, now: @later)

      assert %{units: 0, store_kept: [], stopped: nil} = result
      assert length(result.deleted) == 6
      assert Enum.map(result.versions_remain, & &1.stamp) == [@a, @f, @b]

      # Asked once in the pass, then one DeleteObject per file, as before.
      assert FakeS3.count(store, :list_versions) == 1
      assert FakeS3.count(store, :delete_object) == 6
      assert left(store, @a) == [3, 3]
      assert status(@a, config.key) == "pruned"

      assert [line] = KilnCMS.Backups.Steps.store_lines("Bucket", result)
      assert line =~ "took 6 file(s) of 3 backup(s) out of the listing"
      assert line =~ "s3:ListBucketVersions"
      assert line =~ "lifecycle rule"
    end

    test "an unversioned bucket and that key see one refused listing and today's deletes", %{
      dir: dir,
      config: config
    } do
      store = FakeS3.start()
      seed_s3(store, config.key)
      FakeS3.inject(store, :list_versions, {:error, 403, "AccessDenied"}, times: :infinity)

      assert {:ok, %{units: 3, store_kept: [], versions_remain: [], stopped: nil} = result} =
               prune(dir, config, now: @later)

      assert length(result.deleted) == 6
      assert KilnCMS.Backups.Steps.store_lines("Bucket", result) == []

      asked = store |> FakeS3.requests() |> Enum.map(&elem(&1, 0)) |> Enum.frequencies()
      assert asked == %{list_objects: 2, list_versions: 1, delete_object: 6}
    end

    test "a store without the versions call is asked once in the pass, then pruned as before", %{
      dir: dir,
      config: config
    } do
      store = FakeS3.start()
      seed_s3(store, config.key)
      FakeS3.inject(store, :list_versions, {:error, 501, "NotImplemented"}, times: :infinity)

      assert {:ok, %{units: 3, versions_remain: [], stopped: nil}} =
               prune(dir, config, now: @later)

      assert FakeS3.count(store, :list_versions) == 1
      assert FakeS3.count(store, :delete_object) == 6
    end

    test "a key that may not delete: every unit kept, none deleted or marked, and no failure", %{
      dir: dir,
      config: config
    } do
      store = FakeS3.start()
      seed_s3(store, config.key)
      FakeS3.inject(store, :list_versions, {:error, 403, "AccessDenied"}, times: :infinity)
      FakeS3.inject(store, :delete_object, {:error, 403, "AccessDenied"}, times: :infinity)

      assert {:ok, result} = prune(dir, config, now: @later)

      assert %{deleted: [], units: 0, stopped: nil, versions_remain: []} = result

      assert Enum.map(result.store_kept, &{&1.stamp, &1.reason}) ==
               Enum.map([@a, @f, @b], &{&1, :delete_refused})

      for stamp <- [@a, @f, @b], do: assert(status(stamp, config.key) == "ok")
      # One try per unit: its sidecar is not asked for after the dump stays.
      assert FakeS3.count(store, :delete_object) == 3

      assert [line] = KilnCMS.Backups.Steps.store_lines("Bucket", result)
      assert line =~ "left 3 old backup(s) the store would not delete"
      assert line =~ "s3:DeleteObject"
    end

    test "a key that may list versions but not delete them names the permission", %{
      dir: dir,
      config: config
    } do
      store = FakeS3.start()
      seed_s3(store, config.key)
      FakeS3.inject(store, :delete_version, {:error, 403, "AccessDenied"}, times: :infinity)

      assert {:ok, %{deleted: [], units: 0, stopped: nil} = result} =
               prune(dir, config, now: @later)

      assert length(result.store_kept) == 3
      assert FakeS3.count(store, :delete_object) == 0
      assert [line] = KilnCMS.Backups.Steps.store_lines("Bucket", result)
      assert line =~ "s3:DeleteObjectVersion"
    end

    test "a delete that fails for another reason stops the pass, as before", %{
      dir: dir,
      config: config
    } do
      store = FakeS3.start(versioning: true)
      seed_s3(store, config.key)
      FakeS3.inject(store, :delete_version, {:error, 500, "InternalError"}, times: :infinity)

      assert {:ok, %{deleted: [], units: 0, store_kept: [], stopped: {:delete, name, reason}}} =
               prune(dir, config, now: @later)

      assert name == hd(dump_and_sidecar(@a))
      assert reason =~ "HTTP 500"
      assert left(store, @a) == [2, 2]
      assert status(@a, config.key) == "ok"
    end

    test "a dry run names what the store kept as nothing, and asks for no version", %{
      dir: dir,
      config: config
    } do
      store = FakeS3.start(versioning: true)
      seed_s3(store, config.key)

      assert {:ok, %{deleted: [], units: 0, store_kept: [], versions_remain: [], plan: plan}} =
               prune(dir, config, now: @later, dry_run: true)

      assert length(plan.delete) == 3
      assert FakeS3.count(store, :list_versions) == 0
      assert left(store, @a) == [2, 2]
    end

    test "only Kiln's own S3 adapter may say a file was kept: from any other it is a failure", %{
      dir: dir,
      key: key
    } do
      run!(@a, [key])
      run!(@b, [key])

      config =
        fake(key, %{
          "entries" => listed(@a) ++ listed(@b),
          "delete_mode" => "kept"
        })

      assert {:ok, %{deleted: [], units: 0, store_kept: [], stopped: {:delete, _name, reason}}} =
               prune(dir, config)

      assert reason =~ "kept"
    end
  end

  describe "the off-site step" do
    @describetag :pg_tools

    # A Local destination's directory, seeded with backups as an earlier run
    # (or another installation) left them, 400 days old.
    defp seed(path, stamps) do
      for stamp <- stamps, name <- dump_and_sidecar(stamp) do
        file = Path.join([path, "db", name])
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, "old #{name}")
        File.touch!(file, System.os_time(:second) - 400 * @day)
      end
    end

    defp current_run do
      Backups.list_runs!(actor: Backups.system())
      |> Enum.max_by(& &1.started_at, DateTime)
    end

    defp local!(tmp_dir, attrs \\ %{}) do
      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :local_destination_roots, [
          tmp_dir
        ])
      )

      path = Path.join(tmp_dir, "site")
      File.mkdir_p!(path)

      row =
        Backups.create_backup_destination!(
          Map.merge(%{name: "Disk", kind: "local", settings: %{"path" => path}}, attrs),
          actor: BackupSchedules.platform_admin()
        )

      {row, path}
    end

    defp present?(path, stamp),
      do: Enum.all?(dump_and_sidecar(stamp), &File.regular?(Path.join([path, "db", &1])))

    # `:tmp_dir`: a Local destination's path may hold no symlink, and the
    # system temp directory sits behind one on macOS.
    @tag :tmp_dir
    test "prunes what this installation sent there, reports the rest, and counts it on the run",
         %{tmp_dir: tmp_dir} do
      {row, path} = local!(tmp_dir)
      key = "dest:" <> row.id
      run!(@a, [key])
      run!(@b, [key])
      seed(path, [@a, @f, @b])

      assert :ok = BackupChain.run()
      run = current_run()

      assert run.offsite_status == :complete
      assert %{status: :ok, pruned: 1} = Enum.find(run.destinations, &(&1.key == key))

      refute present?(path, @a)
      assert present?(path, @f)
      assert present?(path, @b)
      assert present?(path, run.stamp)

      messages = Enum.map(run.log, & &1.message)
      assert "Retention on Disk removed 2 file(s) from 1 backup(s)" in messages
      assert Enum.any?(messages, &(&1 =~ "Retention on Disk left 1 old backup(s)" and &1 =~ @f))

      assert [%{destinations: %{^key => %{"status" => "pruned"}}}] = stored(@a).artifacts
    end

    # A backup chain whose start step runs, then `between`, then the rest:
    # what a change made while a backup runs meets.
    defp run_with(between) do
      BackupChain.listen(fn ->
        {:ok, %{status: :started, chain: chain}} =
          Backups.request([trigger: "manual"], Backups.system())

        BackupChain.drain(with_recursion: false)
        assert [%{status: :pending}] = current_run().destinations
        between.()
        BackupChain.drain()
        BackupChain.settled(chain)
      end)
    end

    defp plugin!(name, kind, position) do
      Backups.create_backup_destination!(
        %{name: name, kind: kind, position: position, settings: %{}},
        actor: BackupSchedules.platform_admin()
      )
    end

    defp destination_of(run, row), do: Enum.find(run.destinations, &(&1.key == "dest:" <> row.id))

    # Each way `supports/0` can go missing after the files were sent (#4043).
    for mode <- [:sleep, :raise, :exit, :malformed] do
      test "a plugin whose supports/0 goes wrong (#{mode}) during the uploads: nothing aborted, " <>
             "listed, deleted or recorded as pruned, and the skip is said" do
        MuteDestinations.install!([Mute], entries: listed(@a) ++ listed(@b))
        row = plugin!("Store", "mute_test", 0)
        key = "dest:" <> row.id
        run!(@a, [key])
        run!(@b, [key])
        # It says it can when the destination is reached, and not once a file is sent.
        MuteDestinations.mute_after_put!(Mute, :supports, unquote(mode))

        assert :ok = BackupChain.run()
        run = current_run()

        assert MuteDestinations.did() |> Enum.uniq() == [{Mute, :put}]
        assert %{status: :ok} = sent = destination_of(run, row)
        assert sent.pruned in [nil, 0]
        assert [%{destinations: %{^key => %{"status" => "ok"}}}] = stored(@a).artifacts

        assert Enum.any?(
                 run.log,
                 &(&1.level == :error and
                     &1.message =~ "Retention on Store skipped: a plugin didn't say in time" and
                     &1.message =~ "nothing was deleted")
               )

        # Not cleared, as it is where there is no retention.
        assert [%{outcome: :skipped}] =
                 Backups.list_backup_notices!(actor: Backups.system())
                 |> Enum.filter(&(&1.scope == key))
      end
    end

    test "a plugin that doesn't say its kind: tried again, then that destination fails, and " <>
           "one listed before it is still sent to" do
      MuteDestinations.install!([Chatty, Mute])
      mute = plugin!("Mute", "mute_test", 0)
      chatty = plugin!("Chatty", "chatty_test", 1)
      MuteDestinations.mute!(Mute, :kind, :sleep)

      assert :ok = BackupChain.run()
      run = current_run()

      assert MuteDestinations.did() |> Enum.map(&elem(&1, 0)) |> Enum.uniq() == [Chatty]
      assert %{status: :ok} = destination_of(run, chatty)
      assert %{status: :failed, permanent: false, error: error} = destination_of(run, mute)
      assert error =~ "a plugin didn't answer in time"
      refute error =~ "not installed"

      assert Enum.any?(
               run.log,
               &(&1.message =~ "Mute: a plugin didn't" and &1.message =~ "retrying")
             )
    end

    @tag :tmp_dir
    test "keeps another backup directory's backups, and says so", %{tmp_dir: tmp_dir} do
      {row, path} = local!(tmp_dir)
      key = "dest:" <> row.id
      run!(@a, [key], :succeeded, %{dir_id: Ecto.UUID.generate()})
      run!(@b, [key])
      seed(path, [@a, @b])

      assert :ok = BackupChain.run()
      run = current_run()

      assert present?(path, @a)
      assert %{status: :ok, pruned: 0} = Enum.find(run.destinations, &(&1.key == key))

      messages = Enum.map(run.log, & &1.message)

      assert ("Retention on Disk kept 1 backup(s) sent by another backup directory " <>
                "(see Destinations)") in messages

      refute Enum.any?(messages, &(&1 =~ "Retention on Disk left"))
    end

    @tag :tmp_dir
    test "an adoption made while a backup runs is obeyed by its pass", %{tmp_dir: tmp_dir} do
      {row, path} = local!(tmp_dir)
      key = "dest:" <> row.id
      retired = Ecto.UUID.generate()
      run!(@a, [key], :succeeded, %{dir_id: retired})
      run!(@b, [key])
      seed(path, [@a, @b])

      assert :ok =
               run_with(fn ->
                 Backups.adopt_backup_directories!(row, %{adopt: [retired]},
                   actor: BackupSchedules.platform_admin()
                 )
               end)

      refute present?(path, @a)
      assert present?(path, @b)
      assert %{pruned: 1} = Enum.find(current_run().destinations, &(&1.key == key))
    end

    @tag :tmp_dir
    test "an adoption removed while a backup runs is obeyed by its pass", %{tmp_dir: tmp_dir} do
      {row, path} = local!(tmp_dir)
      key = "dest:" <> row.id
      retired = Ecto.UUID.generate()
      admin = BackupSchedules.platform_admin()
      run!(@a, [key], :succeeded, %{dir_id: retired})
      run!(@b, [key])
      seed(path, [@a, @b])

      row = Backups.adopt_backup_directories!(row, %{adopt: [retired]}, actor: admin)

      assert :ok =
               run_with(fn ->
                 Backups.adopt_backup_directories!(row, %{release: [retired]}, actor: admin)
               end)

      assert present?(path, @a)
      assert %{pruned: 0} = Enum.find(current_run().destinations, &(&1.key == key))
    end

    @tag :tmp_dir
    test "with prune off, nothing is deleted", %{tmp_dir: tmp_dir} do
      {row, path} = local!(tmp_dir, %{prune: false})
      key = "dest:" <> row.id
      run!(@a, [key])
      run!(@b, [key])
      seed(path, [@a, @b])

      # #2487: an earlier skip there is cleared, since nothing prunes it now.
      Backups.report_backup_notice!(
        %{kind: :retention, scope: key, outcome: :skipped, reason: "x", at: DateTime.utc_now()},
        actor: Backups.system()
      )

      assert :ok = BackupChain.run()

      assert present?(path, @a)
      assert %{pruned: 0} = Enum.find(current_run().destinations, &(&1.key == key))
      assert Backups.list_backup_notices!(actor: Backups.system()) == []
    end

    test "a listing that fails logs the skipped line; the destination stays reached" do
      row =
        KilnCMS.Test.BackupDestinations.destination!(%{
          name: "Bucket",
          settings: %{"mode" => "ok", "list_mode" => "fail"}
        })

      key = "dest:" <> row.id

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:kiln_cms, :backups, :retention, :skipped]
        ])

      assert :ok = BackupChain.run()

      # #2487: the same event local retention emits, scoped to the
      # destination, and a notice naming it.
      assert_received {[:kiln_cms, :backups, :retention, :skipped], ^ref, %{count: 1},
                       %{scope: :destination, destination: ^key, reason: {:list, _}}}

      assert [
               %{
                 scope: {:destination, ^key},
                 label: "Bucket",
                 outcome: :skipped,
                 reason: "couldn't list the destination" <> _
               }
             ] = Backups.status().retention

      run = current_run()

      assert run.offsite_status == :complete

      assert %{status: :ok, pruned: 0} =
               Enum.find(run.destinations, &(&1.key == "dest:" <> row.id))

      assert Enum.any?(
               run.log,
               &(&1.level == :error and
                   &1.message =~ "Retention on Bucket skipped: couldn't list the destination" and
                   &1.message =~ "nothing was deleted")
             )

      # A clean pass there clears it.
      Backups.update_backup_destination!(row, %{settings: %{"mode" => "ok"}},
        actor: KilnCMS.Test.BackupSchedules.platform_admin()
      )

      assert :ok = BackupChain.run()
      assert Backups.status().retention == []
    end

    # An rclone that logs its argv to the returned path and succeeds, with
    # `BACKUP_RCLONE_REMOTE` set to `r2:kiln`. Its `lsjson` of `db/` lists
    # the dumps and sidecars of `stamps`, 400 days old (#2950).
    defp env_rclone!(base, stamps \\ []) do
      bin = Path.join(base, "bin")
      log = Path.join(base, "rclone.log")
      listing = Path.join(base, "db.json")
      File.mkdir_p!(bin)

      modified =
        (System.os_time(:second) - 400 * @day) |> DateTime.from_unix!() |> DateTime.to_iso8601()

      File.write!(
        listing,
        Jason.encode!(
          for stamp <- stamps, name <- dump_and_sidecar(stamp) do
            %{"Name" => name, "Size" => 10, "ModTime" => modified, "IsDir" => false}
          end
        )
      )

      File.write!(Path.join(bin, "rclone"), """
      #!/bin/sh
      echo "$*" >> "#{log}"
      case "$1 $3" in
        "lsjson "*/db) cat "#{listing}" ;;
        "lsjson "*) echo "[]" ;;
      esac
      exit 0
      """)

      File.chmod!(Path.join(bin, "rclone"), 0o755)
      System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))

      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :rclone_remote, "r2:kiln")
      )

      log
    end

    test "a plugin's destination beside BACKUP_RCLONE_REMOTE is reached but not pruned",
         %{base: base} do
      env_rclone!(base)

      row =
        KilnCMS.Test.BackupDestinations.destination!(%{
          name: "Bucket",
          settings: %{"mode" => "ok"}
        })

      key = "dest:" <> row.id
      run!(@a, [key])
      run!(@b, [key])

      assert :ok = BackupChain.run()
      run = current_run()

      assert run.offsite_status == :complete
      assert %{status: :ok, pruned: 0} = Enum.find(run.destinations, &(&1.key == key))

      assert Enum.any?(
               run.log,
               &(&1.level == :error and
                   &1.message ==
                     "Retention on Bucket skipped: can't confirm it doesn't overlap " <>
                       "BACKUP_RCLONE_REMOTE; nothing was deleted")
             )
    end

    # A Local row saved while BACKUP_RCLONE_REMOTE pointed elsewhere, then
    # the env remote moved over it: retention must not reach the env copy.
    @tag :tmp_dir
    test "a destination BACKUP_RCLONE_REMOTE now overlaps is reached but not pruned",
         %{base: base, tmp_dir: tmp_dir} do
      {row, path} = local!(tmp_dir)
      key = "dest:" <> row.id
      run!(@a, [key])
      run!(@b, [key])
      seed(path, [@a, @f, @b])

      env_rclone!(base)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.put(Application.get_env(:kiln_cms, KilnCMS.Backups), :rclone_remote, tmp_dir)
      )

      assert :ok = BackupChain.run()
      run = current_run()

      assert %{status: :ok, pruned: 0} = Enum.find(run.destinations, &(&1.key == key))
      assert present?(path, @a)

      assert Enum.any?(
               run.log,
               &(&1.level == :error and
                   &1.message ==
                     "Retention on Disk skipped: it overlaps BACKUP_RCLONE_REMOTE; " <>
                       "nothing was deleted")
             )
    end

    test "with BACKUP_RCLONE_REMOTE_PRUNE off, the env destination is never listed or pruned, " <>
           "and an old notice there is cleared",
         %{base: base, dir: dir} do
      log = env_rclone!(base, [@a, @b])
      {:ok, dir_id} = DirId.local(dir)

      run!(@a, ["rclone:r2:kiln"], :succeeded, %{dir_id: dir_id})
      run!(@b, ["rclone:r2:kiln"], :succeeded, %{dir_id: dir_id})

      Backups.report_backup_notice!(
        %{
          kind: :retention,
          scope: "rclone:r2:kiln",
          outcome: :skipped,
          reason: "x",
          at: DateTime.utc_now()
        },
        actor: Backups.system()
      )

      assert :ok = BackupChain.run()

      calls = log |> File.read!() |> String.split("\n", trim: true)
      assert calls != []
      assert Enum.all?(calls, &String.starts_with?(&1, "copy "))
      assert [%{destinations: %{"rclone:r2:kiln" => %{"status" => "ok"}}}] = stored(@a).artifacts
      assert Backups.list_backup_notices!(actor: Backups.system()) == []
    end

    test "with BACKUP_RCLONE_REMOTE_PRUNE on, the env destination is pruned of what this " <>
           "backup directory's in-app runs sent there, and nothing else",
         %{base: base, dir: dir} do
      log = env_rclone!(base, [@a, @f, @b])
      prune_env!(true)
      {:ok, dir_id} = DirId.local(dir)

      run!(@a, ["rclone:r2:kiln"], :succeeded, %{dir_id: dir_id})
      imported!(@f, "rclone:r2:kiln")
      run!(@b, ["rclone:r2:kiln"], :succeeded, %{dir_id: dir_id})

      assert :ok = BackupChain.run()
      run = current_run()

      deleted =
        log
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.filter(&String.starts_with?(&1, "deletefile "))

      assert deleted == Enum.map(dump_and_sidecar(@a), &"deletefile r2:kiln/db/#{&1} -q")

      assert %{status: :ok, pruned: 1} =
               Enum.find(run.destinations, &(&1.key == "rclone:r2:kiln"))

      messages = Enum.map(run.log, & &1.message)
      assert "Retention on r2:kiln removed 2 file(s) from 1 backup(s)" in messages

      assert Enum.any?(
               messages,
               &(&1 =~ "Retention on r2:kiln left 1 old backup(s) no in-app backup of this " and
                   &1 =~ @f)
             )

      assert [%{destinations: %{"rclone:r2:kiln" => %{"status" => "pruned"}}}] =
               stored(@a).artifacts

      assert [%{destinations: %{"rclone:r2:kiln" => %{"status" => "ok"}}}] = stored(@f).artifacts
      assert Backups.status().retention == []
    end

    test "with BACKUP_RCLONE_REMOTE_PRUNE on, a stored destination it can't be told apart " <>
           "from skips it, with a notice, and nothing is listed",
         %{base: base, dir: dir} do
      log = env_rclone!(base, [@a, @b])
      prune_env!(true)
      {:ok, dir_id} = DirId.local(dir)
      run!(@a, ["rclone:r2:kiln"], :succeeded, %{dir_id: dir_id})
      run!(@b, ["rclone:r2:kiln"], :succeeded, %{dir_id: dir_id})

      # Disabled: never sent to, but its files may still be there.
      KilnCMS.Test.BackupDestinations.destination!(%{enabled: false})

      assert :ok = BackupChain.run()
      run = current_run()

      calls = log |> File.read!() |> String.split("\n", trim: true)
      assert Enum.all?(calls, &String.starts_with?(&1, "copy "))

      assert %{status: :ok, pruned: 0} =
               Enum.find(run.destinations, &(&1.key == "rclone:r2:kiln"))

      assert Enum.any?(
               run.log,
               &(&1.level == :error and
                   &1.message =~ "Retention on r2:kiln skipped: a stored backup destination's" and
                   &1.message =~ "nothing was deleted")
             )

      assert [%{scope: {:destination, "rclone:r2:kiln"}, outcome: :skipped}] =
               Backups.status().retention
    end
  end

  # #2222: a WebDAV server, against the in-memory FakeWebdav.
  describe "WebDAV destinations" do
    alias KilnCMS.Test.FakeWebdav

    @webdav_root "/remote.php/dav/files/alice"

    defp webdav_row(url, username \\ "alice"),
      do: row("webdav", %{"url" => url, "username" => username})

    test "prune_blocker/3: the env remote can't be compared with a WebDAV folder either way" do
      own = webdav_row("https://cloud.test/dav/kiln")

      assert Retention.prune_blocker(:env, [own], @env) == :destination_webdav
      assert Retention.prune_blocker(stored_config(own), [own], @env) == :env_overlap_unknown
      assert Retention.prune_blocker(stored_config(own), [own], nil) == nil
    end

    test "prune_blocker/3: nested on one account is an overlap; on another host, port or " <>
           "account, possibly one" do
      own = webdav_row("https://cloud.test/dav/kiln")
      config = stored_config(own)

      inner = webdav_row("https://cloud.test/dav/kiln/inner")
      assert Retention.prune_blocker(config, [own, inner], nil) == :destination_overlap

      for other <- [
            webdav_row("https://10.0.0.5/DAV/Kiln/inner"),
            webdav_row("https://cloud.test:8443/dav"),
            webdav_row("https://cloud.test/dav/kiln", "bob")
          ] do
        assert Retention.prune_blocker(config, [own, other], nil) ==
                 :destination_overlap_possible_webdav,
               inspect(other.settings)
      end

      apart = webdav_row("https://cloud.test/dav/other")
      assert Retention.prune_blocker(config, [own, apart], nil) == nil

      # Never compared with another kind.
      sftp =
        row("sftp", %{
          "host" => "cloud.test",
          "port" => 22,
          "username" => "alice",
          "path" => "/dav/kiln"
        })

      assert Retention.prune_blocker(config, [own, sftp], nil) == nil
    end

    test "run_on_destination/3 deletes only owned, aged units from the server", %{
      dir: dir,
      key: key
    } do
      fake = FakeWebdav.start(dav_root: @webdav_root)
      old = DateTime.from_unix!(@now - 400 * @day)
      base = @webdav_root <> "/Backups"
      other = "20200105-000000"

      run!(@a, [key])
      run!(other, [key], :succeeded, %{dir_id: Ecto.UUID.generate()})
      run!(@b, [key])

      for stamp <- [@a, other, @b], name <- dump_and_sidecar(stamp) do
        FakeWebdav.put_file(fake, "#{base}/db/#{name}", "x", old)
      end

      config = %Config{
        id: nil,
        key: key,
        kind: "webdav",
        settings: %{"url" => "https://dav.test" <> base, "username" => "alice"},
        secrets: %{"password" => "app-password-123"}
      }

      assert {:ok, %{deleted: deleted}} = prune(dir, config)
      assert Enum.sort(deleted) == Enum.sort(dump_and_sidecar(@a))

      remaining =
        for path <- FakeWebdav.paths(fake),
            String.starts_with?(path, base <> "/db/"),
            do: Path.basename(path)

      assert remaining == Enum.sort(dump_and_sidecar(other) ++ dump_and_sidecar(@b))
    end

    # An unsized file used to be invisible; it must never make more go (#3838).
    test "run_on_destination/3 deletes nothing when a file's size isn't told", %{
      dir: dir,
      key: key
    } do
      old = DateTime.from_unix!(@now - 400 * @day)
      base = @webdav_root <> "/Backups"
      for stamp <- [@a, @b], do: run!(stamp, [key])

      config = %Config{
        id: nil,
        key: key,
        kind: "webdav",
        settings: %{"url" => "https://dav.test" <> base, "username" => "alice"},
        secrets: %{"password" => "app-password-123"}
      }

      fake = FakeWebdav.start(dav_root: @webdav_root, sizes: false)

      for stamp <- [@a, @b], name <- dump_and_sidecar(stamp) do
        FakeWebdav.put_file(fake, "#{base}/db/#{name}", "x", old)
      end

      before = FakeWebdav.paths(fake)
      assert {:error, {:list, {:permanent, message}} = reason} = prune(dir, config)
      assert message =~ "doesn't tell the size of db/"
      assert Retention.describe(reason) =~ "doesn't tell the size of db/"
      assert FakeWebdav.paths(fake) == before
      assert FakeWebdav.count(fake, :delete) == 0
    end
  end
end
