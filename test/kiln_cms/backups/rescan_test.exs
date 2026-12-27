defmodule KilnCMS.Backups.RescanTest do
  @moduledoc """
  `KilnCMS.Backups.rescan/2` (#3838): sets on the destinations that aren't in
  history, recorded once as `origin: :found`, reported when anything speaks
  against them, audited, and never deleted by retention.

  The destinations are real directories (the `local` adapter), and the test
  adapters where a store must fail or lie. `async: false`: it changes the
  VM-wide `KilnCMS.Backups` env, and one rescan runs at a time.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Rescan, Retention}
  alias KilnCMS.Security
  alias KilnCMS.Test.{BackupDestinations, BackupSchedules, FakeWebdav, MuteDestinations}

  @moduletag :capture_log
  @moduletag :tmp_dir

  @a "20260101-000000"
  @b "20260102-000000"
  @c "20260103-000000"

  setup %{tmp_dir: tmp} do
    dir = Path.join(tmp, "backups")
    sites = Path.join(tmp, "sites")
    for sub <- ["db", "media"], do: File.mkdir_p!(Path.join(dir, sub))
    File.mkdir_p!(sites)

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    action = KilnCMS.Backups.Run.Actions.Rescan
    seams = Application.get_env(:kiln_cms, action)

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original,
        enabled: true,
        dir: dir,
        media_dir: nil,
        rclone_remote: nil,
        keep_days: 14,
        local_destination_roots: [sites]
      )
    )

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)

      if seams,
        do: Application.put_env(:kiln_cms, action, seams),
        else: Application.delete_env(:kiln_cms, action)
    end)

    %{dir: dir, sites: sites, admin: BackupSchedules.platform_admin()}
  end

  defp seams!(opts),
    do: Application.put_env(:kiln_cms, KilnCMS.Backups.Run.Actions.Rescan, opts)

  # A stored `local` destination over a directory of its own.
  defp site!(%{sites: sites, admin: admin}, name) do
    path = Path.join(sites, name)
    for sub <- ["db", "media"], do: File.mkdir_p!(Path.join(path, sub))

    row =
      Backups.create_backup_destination!(
        %{name: name, kind: "local", settings: %{"path" => path}},
        actor: admin
      )

    %{path: path, key: "dest:#{row.id}", row: row}
  end

  defp put!(path, name, content \\ "PGDMP", age_s \\ 30 * 86_400) do
    sub = if String.starts_with?(name, "kiln-media-"), do: "media", else: "db"
    file = Path.join([path, sub, name])
    File.write!(file, content)
    File.touch!(file, System.os_time(:second) - age_s)
    file
  end

  defp dump(stamp), do: "kiln-db-#{stamp}.dump"
  defp part(stamp, n), do: Artifact.part_name(stamp, n, false)

  defp stored(stamp), do: Backups.get_run_by_stamp!(stamp, actor: Backups.system())
  defp stamps, do: Enum.map(Backups.list_runs!(actor: Backups.system()), & &1.stamp)

  defp user!(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "rescan-#{role}@example.com",
      hashed_password: "x",
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp events(admin),
    do:
      Enum.filter(
        Security.list_instance_events!(actor: admin),
        &(&1.type == :backup_rescanned)
      )

  defp store(result, name), do: Enum.find(result.destinations, &(&1.label == name))

  describe "recording" do
    test "a set on one destination becomes one found row, once", %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))
      put!(nas.path, part(@a, 1), "one")
      put!(nas.path, part(@a, 2), "two!")
      put!(nas.path, Artifact.sidecar_name(:media, @a))

      assert {:ok, result} = Backups.rescan(admin)

      assert [%{stamp: @a, components: [:db, :media], bytes: 12, destinations: ["nas"]}] =
               result.registered

      run = stored(@a)
      assert %{origin: :found, status: :succeeded, trigger: "rescan"} = run
      assert [%{status: :ok, label: "nas"}] = run.destinations
      assert run.destinations |> hd() |> Map.get(:key) == nas.key
      refute Enum.any?(run.artifacts, & &1.verified)

      for artifact <- run.artifacts,
          do: assert(artifact.destinations == %{nas.key => %{"status" => "ok"}})

      assert {:ok, %{registered: [], counts: %{known: 1, registered: 0}}} = Backups.rescan(admin)
      assert stamps() == [@a]
      assert stored(@a) == run
    end

    test "one set on two destinations is one row naming both, a disabled one too",
         %{admin: admin} = context do
      nas = site!(context, "nas")
      off = site!(context, "off")
      Backups.update_backup_destination!(off.row, %{enabled: false}, actor: admin)
      for site <- [nas, off], do: put!(site.path, dump(@a))

      assert {:ok, %{registered: [%{destinations: names}]}} = Backups.rescan(admin)
      assert Enum.sort(names) == ["nas", "off"]

      assert [artifact] = stored(@a).artifacts
      assert artifact.destinations |> Map.keys() |> Enum.sort() == Enum.sort([nas.key, off.key])
      assert stamps() == [@a]
    end

    test "copies that differ are reported, never merged or recorded",
         %{admin: admin} = context do
      nas = site!(context, "nas")
      off = site!(context, "off")
      # Sizes, then units.
      put!(nas.path, dump(@a), "PGDMP")
      put!(off.path, dump(@a), "PGDMP and more")
      for site <- [nas, off], do: put!(site.path, dump(@b))
      put!(nas.path, "kiln-media-#{@b}.tar.gz")

      assert {:ok, result} = Backups.rescan(admin)

      assert [{@b, :conflicting}, {@a, :conflicting}] =
               Enum.map(result.not_recorded, &{&1.stamp, &1.reason})

      assert %{conflicting: 2, registered: 0} = result.counts
      assert stamps() == []
    end

    test "an incomplete or empty set is reported, and recorded once it is whole",
         %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a), "")
      put!(nas.path, part(@b, 2))
      put!(nas.path, Artifact.sidecar_name(:media, @b))

      assert {:ok, result} = Backups.rescan(admin)
      assert Enum.map(result.not_recorded, & &1.reason) == [:incomplete, :incomplete]
      assert stamps() == []

      put!(nas.path, part(@b, 1))
      assert {:ok, %{registered: [%{stamp: @b}]}} = Backups.rescan(admin)
    end

    # `restore.sh` refuses each of them beside an empty sidecar.
    test "a set with an empty checksum sidecar is reported, and recorded once it is repaired",
         %{admin: admin} = context do
      nas = site!(context, "nas")
      single = "kiln-media-#{@c}.tar.gz"
      for file <- [part(@a, 1), part(@a, 2), dump(@b), single], do: put!(nas.path, file)

      sidecars = [
        Artifact.sidecar_name(:media, @a),
        Artifact.sidecar_name(:db, @b),
        Artifact.sidecar_name(:media, @c)
      ]

      for sidecar <- sidecars, do: put!(nas.path, sidecar, "")

      assert {:ok, %{registered: []} = result} = Backups.rescan(admin)

      assert Enum.map(result.not_recorded, &{&1.stamp, &1.reason, &1.detail}) ==
               for(stamp <- [@c, @b, @a], do: {stamp, :incomplete, "empty checksum sidecar"})

      assert stamps() == []

      for sidecar <- sidecars, do: put!(nas.path, sidecar, "a line")
      assert {:ok, %{registered: [_, _, _], not_recorded: []}} = Backups.rescan(admin)
      assert Enum.sort(stamps()) == [@a, @b, @c]
    end

    test "an empty sidecar with nothing of its kind beside it says nothing about the set",
         %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))
      put!(nas.path, Artifact.sidecar_name(:media, @a), "")

      assert {:ok, %{registered: [%{stamp: @a, components: [:db]}]}} = Backups.rescan(admin)
    end

    test "a stamp in history is never modified", %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a), "other content")

      run =
        Backups.import_run!(
          %{
            stamp: @a,
            trigger: "cron",
            status: :failed,
            components: [:db],
            started_at: ~U[2026-01-01 00:00:00Z],
            finished_at: ~U[2026-01-01 00:01:00Z],
            error: "boom"
          },
          actor: Backups.system()
        )

      before = stored(run.stamp)
      assert {:ok, %{registered: [], counts: %{known: 1}}} = Backups.rescan(admin)
      assert stored(@a) == before
    end

    test "a set younger than the wait is left for later, as is one still local",
         %{admin: admin, dir: dir} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a), "PGDMP", Rescan.settle_s() - 600)
      # Its local copy is too fresh for the importer.
      put!(nas.path, dump(@b))
      put!(dir, dump(@b), "PGDMP", 0)

      assert {:ok, %{registered: [], counts: %{pending: 2}}} = Backups.rescan(admin)
      assert stamps() == []
    end

    test "local sets are imported as before, and stay :imported",
         %{admin: admin, dir: dir} = context do
      nas = site!(context, "nas")
      for path <- [dir, nas.path], do: put!(path, dump(@a))

      assert {:ok, %{local: %{summary: %{imported: 1}}, counts: %{known: 1}}} =
               Backups.rescan(admin)

      assert %{origin: :imported} = stored(@a)
    end

    test "without destinations, no destination is asked", %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))

      assert {:ok, %{scope: :local, destinations: [], registered: []}} =
               Backups.rescan(admin, destinations: false)

      assert stamps() == []
    end

    test "a pass records so many, each destination in turn", %{admin: admin} = context do
      nas = site!(context, "nas")
      off = site!(context, "off")
      for stamp <- [@b, @c], do: put!(nas.path, dump(stamp))
      put!(off.path, dump(@a))
      seams!(max_new: 2)

      assert {:ok, %{registered: registered, counts: %{remaining: 1}}} = Backups.rescan(admin)
      assert Enum.map(registered, & &1.stamp) == [@c, @a]
      assert {:ok, %{registered: [%{stamp: @b}]}} = Backups.rescan(admin)
    end

    test "a set that can't be written doesn't stop the others", %{admin: admin} = context do
      nas = site!(context, "nas")
      for stamp <- [@a, @b], do: put!(nas.path, dump(stamp))

      seams!(
        register: fn attrs ->
          if attrs.stamp == @b,
            do: {:error, :nope},
            else: Backups.register_found_run(attrs, actor: Backups.system())
        end
      )

      assert {:ok, result} = Backups.rescan(admin)
      assert [%{stamp: @a}] = result.registered
      assert [%{stamp: @b, reason: :failed}] = result.not_recorded
      assert stamps() == [@a]
      assert [%{metadata: %{"outcome" => "partial", "registered" => 1}}] = events(admin)
    end
  end

  describe "a destination that fails or lies" do
    test "a failed listing is its own, and the others go on", %{admin: admin} = context do
      BackupDestinations.destination!(
        %{name: "Broken", settings: %{"mode" => "ok", "list_mode" => "fail"}},
        admin
      )

      BackupDestinations.destination!(
        %{name: "Blows up", settings: %{"mode" => "ok", "list_mode" => "raise"}},
        admin
      )

      nas = site!(context, "nas")
      put!(nas.path, dump(@a))

      assert {:ok, result} = Backups.rescan(admin)
      assert [%{stamp: @a}] = result.registered
      assert %{state: :failed, error: error} = store(result, "Broken")
      refute error =~ "fake-secret-token-123"
      assert %{state: :failed} = store(result, "Blows up")
      assert %{state: :listed, sets: 1} = store(result, "nas")
      assert [%{metadata: %{"outcome" => "partial", "destinations_failed" => 2}}] = events(admin)
    end

    test "a slow one is stopped", %{admin: admin} do
      BackupDestinations.destination!(
        %{name: "Slow", settings: %{"mode" => "ok", "list_mode" => "sleep"}},
        admin
      )

      seams!(list_ms: 50)
      assert {:ok, result} = Backups.rescan(admin)
      assert %{state: :failed} = store(result, "Slow")
    end

    test "a directory that can't be read fails, not reads as empty",
         %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))
      # A file where `media/` should be: fails to list for root too.
      File.rmdir!(Path.join(nas.path, "media"))
      File.write!(Path.join(nas.path, "media"), "")

      assert {:ok, %{registered: []} = result} = Backups.rescan(admin)
      assert %{state: :failed, error: error} = store(result, "nas")
      assert error =~ "not a directory"
    end

    test "only whole backup names in their own directory count", %{admin: admin} do
      old = System.os_time(:second) - 30 * 86_400
      entry = &%{subdir: &1, name: &2, bytes: 5, mtime: old}

      install_lying!(admin, [
        entry.("db", dump(@a)),
        entry.("db", "../" <> dump(@b)),
        entry.("db", "/etc/" <> dump(@b)),
        entry.("db", dump(@b) <> "\n"),
        entry.("db", dump(@b) <> ".partial"),
        entry.("media", dump(@b)),
        entry.("../db", dump(@b)),
        entry.("db", "kiln-db-99999999-999999.dump"),
        entry.("db", "kiln-db-29990101-000000.dump"),
        entry.("db", <<255, 254>>),
        entry.(:db, dump(@c)),
        %{name: dump(@c)},
        :nonsense
      ])

      assert {:ok, result} = Backups.rescan(admin)
      assert [%{stamp: @a}] = result.registered
      assert %{skipped: 2} = result.counts
      assert stamps() == [@a]
    end

    test "a size it doesn't tell is not an empty file", %{admin: admin} do
      old = System.os_time(:second) - 30 * 86_400
      install_lying!(admin, [%{subdir: "db", name: dump(@a), bytes: nil, mtime: old}])

      assert {:ok, %{registered: [%{stamp: @a, bytes: 0}]}} = Backups.rescan(admin)
      assert %{status: :succeeded, log: [_found, %{level: :warn}]} = stored(@a)
    end

    test "copies whose sizes can't be compared say so", %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))
      old = System.os_time(:second) - 30 * 86_400
      install_lying!(admin, [%{subdir: "db", name: dump(@a), bytes: nil, mtime: old}])

      assert {:ok, %{registered: [], not_recorded: [set]}} = Backups.rescan(admin)
      assert %{reason: :conflicting, detail: detail} = set
      assert detail =~ "doesn't tell its file sizes"
    end

    test "a sidecar whose size isn't told is not an empty one", %{admin: admin} do
      old = System.os_time(:second) - 30 * 86_400
      sidecar = Artifact.sidecar_name(:media, @a)

      install_lying!(
        admin,
        for {name, bytes} <- [{part(@a, 1), 5}, {part(@a, 2), 5}, {sidecar, nil}] do
          %{subdir: "media", name: name, bytes: bytes, mtime: old}
        end
      )

      assert {:ok, %{registered: [%{stamp: @a}], not_recorded: []}} = Backups.rescan(admin)
      assert stored(@a).status == :succeeded
    end

    test "one whose plugin was removed is a failure, not a clean result", %{admin: admin} do
      install_lying!(admin, [])
      MuteDestinations.install!([])

      assert {:ok, %{destinations: [%{state: :failed, error: error}]}} = Backups.rescan(admin)
      assert error =~ "not installed"
      assert [%{metadata: %{"outcome" => "partial"}}] = events(admin)
    end

    test "too long a listing, or none, is that destination's failure", %{admin: admin} do
      install_lying!(admin, for(n <- 1..3, do: %{subdir: "db", name: "x#{n}"}))
      seams!(max_entries: 2)
      assert {:ok, %{destinations: [%{state: :failed, error: error}]}} = Backups.rescan(admin)
      assert error =~ "more than 2 files"

      install_lying!(nil, :not_a_list)
      assert {:ok, %{destinations: [%{state: :failed}]}} = Backups.rescan(admin)
    end

    defp install_lying!(admin, entries) do
      MuteDestinations.install!([MuteDestinations.Chatty], entries: entries)

      if admin,
        do:
          Backups.create_backup_destination!(
            %{name: "Lying", kind: "chatty_test", settings: %{}},
            actor: admin
          )
    end
  end

  # One file of a set the store says too little about: recorded without it,
  # the rest would pass for a whole backup, for good.
  describe "a set with a file the listing can't vouch for" do
    @dav "/dav/files/alice"

    for {what, missing} <- [{"media archive", :media}, {"dump", :db}] do
      test "WebDAV: no size for the #{what}: reported, nothing recorded", %{admin: admin} do
        fake = FakeWebdav.start(dav_root: @dav)
        base = @dav <> "/Backups"
        old = DateTime.add(DateTime.utc_now(), -30, :day)

        Backups.create_backup_destination!(
          %{
            name: "cloud",
            kind: "webdav",
            settings: %{"url" => "https://dav.test" <> base, "username" => "alice"},
            secrets: %{"password" => "app-password-123"}
          },
          actor: admin
        )

        files = %{db: "db/#{dump(@a)}", media: "media/kiln-media-#{@a}.tar.gz"}
        {unsized, sized} = Map.pop!(files, unquote(missing))
        for {_kind, file} <- sized, do: FakeWebdav.put_file(fake, "#{base}/#{file}", "x", old)
        FakeWebdav.mkdir(fake, "#{base}/#{Path.dirname(unsized)}")

        extra = fn p ->
          "<#{p}response><#{p}href>#{base}/#{unsized}</#{p}href><#{p}propstat><#{p}prop>" <>
            "<#{p}resourcetype/></#{p}prop><#{p}status>HTTP/1.1 200 OK</#{p}status>" <>
            "</#{p}propstat></#{p}response>"
        end

        FakeWebdav.inject(fake, :propfind, {:extra, extra},
          path: "#{base}/#{Path.dirname(unsized)}"
        )

        assert {:ok, %{registered: []} = result} = Backups.rescan(admin)
        assert %{state: :failed, error: error} = store(result, "cloud")
        assert error =~ "doesn't tell the size of #{unsized}"
        assert stamps() == []

        # Once the server tells it, the whole set is recorded.
        FakeWebdav.put_file(fake, "#{base}/#{unsized}", "x", old)
        assert {:ok, %{registered: [set]}} = Backups.rescan(admin)
        assert set.components == [:db, :media]
      end
    end

    test "a media archive that is a link: reported, nothing recorded",
         %{admin: admin, sites: sites} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))
      archive = "kiln-media-#{@a}.tar.gz"
      File.write!(Path.join(sites, "elsewhere.tar.gz"), "media")
      File.ln_s!(Path.join(sites, "elsewhere.tar.gz"), Path.join([nas.path, "media", archive]))

      assert {:ok, %{registered: []} = result} = Backups.rescan(admin)
      assert %{state: :failed, error: error} = store(result, "nas")
      assert error =~ "#{archive} is not a regular file"
      assert stamps() == []
    end
  end

  describe "who may, and the audit" do
    test "a platform admin's rescan is one event, with counts and the admin",
         %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))
      assert {:ok, _} = Backups.rescan(admin)

      assert [event] = events(admin)
      assert event.actor_id == admin.id

      assert event.metadata == %{
               "outcome" => "ok",
               "destinations" => 1,
               "destinations_failed" => 0,
               "imported" => 0,
               "registered" => 1,
               "known" => 0,
               "not_recorded" => 0
             }

      for {key, _value} <- event.metadata,
          do: assert(key in Security.InstanceEvent.metadata_keys(:backup_rescanned))
    end

    test "anyone else is refused, and nothing is asked or recorded",
         %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))
      [viewer, editor] = Enum.map([:viewer, :editor], &user!/1)

      for actor <- [viewer, editor, nil, KilnCMS.SystemActor.new(:security)] do
        assert {:error, :forbidden} = Backups.rescan(actor)
      end

      assert {:error, %Ash.Error.Forbidden{}} =
               Backups.register_found_run(
                 %{stamp: @a, trigger: "rescan", started_at: DateTime.utc_now()},
                 actor: admin
               )

      assert stamps() == []
      assert events(admin) == []
    end

    test "no event, no found row", %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))

      for answer <- [{:error, :down}, :skipped] do
        seams!(record: fn :backup_rescanned, _opts -> answer end)
        assert {:error, :audit_failed} = Backups.rescan(admin)
        assert stamps() == []
      end
    end

    test "a rescan that crashes records that it failed", %{admin: admin} do
      seams!(max_new: :boom)
      assert {:error, {:crashed, _module}} = Backups.rescan(admin)
      assert [%{metadata: %{"outcome" => "failed"}}] = events(admin)
    end

    test "so does one that exits", %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))
      seams!(register: fn _attrs -> exit(:noproc) end)

      assert {:error, {:crashed, :exit}} = Backups.rescan(admin)
      assert [%{metadata: %{"outcome" => "failed"}}] = events(admin)
      assert stamps() == []
    end
  end

  describe "two at once" do
    test "the second is refused while the first runs", %{admin: admin} do
      test = self()

      seams!(
        importer: fn ->
          send(test, {:in, self()})
          receive do: (:go -> {:ok, %{imported: 0, failed: 0}})
        end
      )

      first = Task.async(fn -> Backups.rescan(admin) end)
      assert_receive {:in, pid}, 5_000
      assert {:error, :already_running} = Backups.rescan(admin)
      send(pid, :go)
      assert {:ok, _} = Task.await(first)
    end

    test "a set another node recorded meanwhile counts as known", %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))

      seams!(
        register: fn attrs ->
          {:ok, _theirs} = Backups.register_found_run(attrs, actor: Backups.system())
          Backups.register_found_run(attrs, actor: Backups.system())
        end
      )

      assert {:ok, %{registered: [], counts: %{known: 1}}} = Backups.rescan(admin)
      assert stamps() == [@a]
    end

    test "goes on, and records its event, when the caller goes away", %{admin: admin} do
      test = self()

      seams!(
        importer: fn ->
          send(test, {:in, self()})
          receive do: (:go -> {:ok, %{imported: 0, failed: 0}})
        end
      )

      caller =
        spawn(fn ->
          Process.put(:"$callers", [test])
          Backups.rescan(admin)
        end)

      assert_receive {:in, pid}, 5_000
      done = Process.monitor(pid)
      Process.exit(caller, :kill)
      send(pid, :go)
      assert_receive {:DOWN, ^done, :process, ^pid, :normal}, 5_000
      assert [%{metadata: %{"outcome" => "ok"}}] = events(admin)
    end
  end

  describe "a found set is foreign" do
    setup %{admin: admin} = context do
      nas = site!(context, "nas")
      put!(nas.path, dump(@a))
      put!(nas.path, Artifact.sidecar_name(:db, @a))
      {:ok, %{registered: [_]}} = Backups.rescan(admin)
      %{nas: nas}
    end

    test "it changes nothing in the backup status" do
      assert %{last_good: nil, last_attempt: nil} = Backups.status().components.db
    end

    test "local retention keeps its files, copied back however old", %{dir: dir} do
      put!(dir, dump(@a), "PGDMP", 900 * 86_400)
      put!(dir, dump(@b), "PGDMP", 0)

      assert {:ok, %{deleted: [], plan: plan}} = Retention.run(dir)
      assert %{reason: :foreign} = Enum.find(plan.keep, &(&1.stamp == @a))
      assert Retention.recheck(dir, @a) == {:skip, :foreign}
      assert File.exists?(Path.join([dir, "db", dump(@a)]))
    end

    test "it is not resumed, cancelled or downloaded", %{admin: admin} do
      run = stored(@a)
      refute Backups.run_resumable?(run)
      assert {:error, _} = Backups.cancel_run(run, %{}, actor: admin)
      assert {:error, :not_found} = Backups.check_download(run.id, dump(@a), admin)
      assert stored(@a) == run
    end
  end
end
