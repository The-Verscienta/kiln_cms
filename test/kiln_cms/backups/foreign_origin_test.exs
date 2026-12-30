defmodule KilnCMS.Backups.ForeignOriginTest do
  @moduledoc """
  A run whose `origin` this release doesn't know (#2225): a set a later
  release recorded with an origin of its own (`'elsewhere'` here), met after a
  rollback or on an old node in a rolling deploy. Written here by raw SQL,
  as no action of this release can write it.

  `origin` is a `KilnCMS.Types.KnownAtom`, so the row loads as an
  `UnknownAtom`. Such a set is foreign: restore-only and never pruned (ADR
  0064). It is not this installation's last good backup or last attempt,
  never counts as reaching a destination, keeps its local files, and every
  list, log and report path reads it without raising.

  A set this release's own Rescan found (`:found`, #3838) is foreign too:
  `KilnCMS.Backups.RescanTest`.

  `async: false`: it changes the VM-wide `KilnCMS.Backups` env.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureIO

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, CLI, LogText, Report, ReportMail, Retention}
  alias KilnCMS.Types.UnknownAtom

  @moduletag :capture_log

  @env "offsite:kiln"
  @env_key "rclone:offsite:kiln"

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_foreign_#{System.unique_integer([:positive])}")
    dir = Path.join(base, "backups")
    for sub <- ["db", "media"], do: File.mkdir_p!(Path.join(dir, sub))

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original,
        enabled: true,
        dir: dir,
        media_dir: nil,
        keep_days: 14,
        stale_after_hours: 36
      )
    )

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      File.rm_rf!(base)
    end)

    %{dir: dir}
  end

  defp put_config!(opts) do
    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(Application.get_env(:kiln_cms, KilnCMS.Backups), opts)
    )
  end

  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours * 3600, :second)

  defp artifact(stamp, destinations \\ %{"local" => %{"status" => "ok"}}),
    do: %{
      kind: :db,
      name: "kiln-db-#{stamp}.dump",
      bytes: 10,
      verified: true,
      destinations: destinations
    }

  # This installation's own succeeded, verified run of the database,
  # started `hours` ago, with Run-level destination `entries`.
  defp app_run!(hours, entries \\ []) do
    at = hours_ago(hours)
    stamp = Artifact.stamp(at)

    run =
      Backups.start_run!(
        %{stamp: stamp, trigger: "manual", components: [:db], started_at: at},
        actor: Backups.system()
      )

    Backups.finish_run!(run, %{artifacts: [artifact(stamp)], destinations: entries},
      actor: Backups.system()
    )
  end

  # A run of `stamp` as a later release would record it: written
  # through the importer's action, then its origin set by raw SQL to one
  # this release doesn't know.
  defp foreign!(stamp, attrs \\ %{}) do
    {sent, attrs} = Map.pop(attrs, :sent, %{"local" => %{"status" => "ok"}})

    at =
      case Artifact.parse_stamp(stamp) do
        {:ok, at} -> at
      end

    run =
      Backups.import_run!(
        Map.merge(
          %{
            stamp: stamp,
            trigger: "rescan",
            status: :succeeded,
            components: [:db],
            started_at: at,
            finished_at: at,
            artifacts: [artifact(stamp, sent)]
          },
          attrs
        ),
        actor: Backups.system()
      )

    KilnCMS.Repo.query!("UPDATE backup_runs SET origin = 'elsewhere' WHERE id = $1::text::uuid", [
      run.id
    ])

    Backups.get_run_by_stamp!(stamp, actor: Backups.system())
  end

  defp foreign_hours_ago!(hours, attrs \\ %{}),
    do: hours |> hours_ago() |> Artifact.stamp() |> foreign!(attrs)

  test "loads as an UnknownAtom, and the history lists it" do
    run = foreign_hours_ago!(1)

    assert run.origin == %UnknownAtom{value: "elsewhere"}

    assert [%{origin: %UnknownAtom{value: "elsewhere"}}] =
             Backups.list_runs!(actor: Backups.system())
  end

  describe "status/0" do
    test "a newer succeeded, verified foreign set is not the last good backup" do
      good = app_run!(40)
      before = Backups.status().components.db
      assert %{last_good: %{stamp: stamp}} = before
      assert stamp == good.stamp

      foreign_hours_ago!(1)

      assert Backups.status().components.db == before
    end

    test "a newer failed foreign set that names no component is not the last attempt" do
      good = app_run!(2)
      before = Backups.status().components.db
      refute before.failed?

      foreign_hours_ago!(1, %{status: :failed, components: [], artifacts: [], error: "boom"})

      assert %{failed?: false, last_attempt: %{stamp: stamp}} = Backups.status().components.db
      assert stamp == good.stamp
    end
  end

  # Needs `pg_dump` and `pg_restore` on PATH: without them backups are
  # unavailable here and no destination is judged at all.
  describe "destination freshness" do
    @describetag :pg_tools

    test "a foreign set that reached the env destination is no attempt on it" do
      put_config!(rclone_remote: @env)
      app_run!(1)

      foreign_hours_ago!(2, %{sent: %{@env_key => %{"status" => "ok"}}})

      assert Backups.status().destinations_stale == []
    end

    test "a foreign set that reached it doesn't make a destination fresh" do
      put_config!(rclone_remote: @env)
      reached = %{key: @env_key, kind: "rclone", label: @env, status: :ok, at: DateTime.utc_now()}
      good = app_run!(40, [reached])

      foreign_hours_ago!(1, %{sent: %{@env_key => %{"status" => "ok"}}})

      assert [%{key: @env_key, last_at: last_at}] = Backups.status().destinations_stale
      assert DateTime.compare(last_at, good.started_at) == :eq
    end
  end

  describe "local retention" do
    defp put_old!(dir, name, days, content \\ "x") do
      path = Path.join([dir, "db", name])
      File.write!(path, content)
      File.touch!(path, System.os_time(:second) - days * 86_400)
    end

    defp left(dir),
      do:
        dir |> Path.join("db") |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "kiln-db-"))

    test "keeps a foreign set's files however old, and gives it neither newest slot", %{
      dir: dir
    } do
      older = "20200101-000000"
      found = "20200201-000000"

      for stamp <- [older, found] do
        put_old!(dir, "kiln-db-#{stamp}.dump", 400)
        line = "#{String.duplicate("a", 64)}  kiln-db-#{stamp}.dump\n"
        put_old!(dir, Artifact.sidecar_name(:db, stamp), 400, line)
      end

      foreign!(found)

      assert {:ok, %{deleted: [], plan: plan}} = Retention.run(dir)

      reasons = Map.new(plan.keep, &{&1.stamp, &1.reason})
      assert reasons[found] == :foreign
      # The cron-made backup the importer just recorded stays this
      # installation's newest verified one, and the last-good marker names it.
      assert reasons[older] == :newest_verified
      assert File.exists?(Path.join([dir, "db", Artifact.good_name(older)]))
      refute File.exists?(Path.join([dir, "db", Artifact.good_name(found)]))

      assert Enum.sort(left(dir)) ==
               Enum.sort(
                 for(
                   stamp <- [older, found],
                   name <- ["kiln-db-#{stamp}.dump", Artifact.sidecar_name(:db, stamp)],
                   do: name
                 )
               )
    end

    test "the marker sync names a foreign set in a .hold, and never removes it", %{dir: dir} do
      found = "20200201-000000"
      put_old!(dir, "kiln-db-#{found}.dump", 400)
      put_old!(dir, Artifact.sidecar_name(:db, found), 400)
      foreign!(found)

      hold = Path.join([dir, "db", Artifact.hold_name(found)])

      assert {:ok, _} = Retention.sync_last_good(dir)
      assert File.exists?(hold)

      # A second sync's stale-hold removal leaves it, and so does a prune.
      assert {:ok, _} = Retention.sync_last_good(dir)
      assert {:ok, %{deleted: []}} = Retention.run(dir)
      assert File.exists?(hold)
    end

    test "the last look before a delete leaves a foreign set alone", %{dir: dir} do
      foreign!("20200201-000000")
      assert Retention.recheck(dir, "20200201-000000") == {:skip, :foreign}
    end
  end

  describe "reading it" do
    test "the CLI list, text and JSON, shows its stored origin" do
      run = foreign_hours_ago!(1)

      {0, text} = cli(["list"])
      assert text =~ ~r/#{run.stamp}\s+succeeded\s+elsewhere\s*db/

      {0, json} = cli(["list", "--json"])
      assert [%{"origin" => "elsewhere", "stamp" => stamp}] = Jason.decode!(json)["runs"]
      assert stamp == run.stamp
    end

    test "the log and the report render it" do
      run = foreign_hours_ago!(1)

      assert LogText.render_text(run, []) =~ "# Origin: elsewhere"

      report = Report.build(run, [], env: [], site_name: "Kiln Test", org: nil)
      assert report.origin == %UnknownAtom{value: "elsewhere"}
      assert ReportMail.subject(report) =~ "Backup report: succeeded on Kiln Test"
      assert %Swoosh.Email{} = ReportMail.build(%{email: "admin@example.com"}, report)
    end

    test "it is never resumable" do
      run = foreign_hours_ago!(1, %{status: :failed, error: "boom"})
      refute Backups.run_resumable?(run)
    end
  end

  defp cli(argv) do
    test = self()
    capture_io(:stderr, fn -> send(test, {:main, CLI.main(argv, [])}) end)
    assert_received {:main, {code, output}}
    {code, IO.iodata_to_binary(output)}
  end
end
