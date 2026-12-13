defmodule KilnCMSWeb.OverviewBackupStatusTest do
  @moduledoc """
  Where backups stand on the home page (part of #2231): the schedule, the
  last verified backup and the off-site copy, in the alert strips and as one
  quiet line under the grid while nothing is wrong. Platform admins only, and
  counts and times only: never a destination's name or key.

  The strips' headlines and schedule sentences are `KilnCMSWeb.BackupLiveTest`'s
  ("the overview warning", "the overview strips with in-app schedules").
  `async: false`: it sets the `KilnCMS.Backups` config, which is VM-global.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.Backups
  alias KilnCMS.Backups.Manifest
  alias KilnCMSWeb.BackupComponents

  @password "password123456"
  @env_key "rclone:offsite:kiln"
  @nas_id "6c1f6a52-6a44-4d3e-9b39-0b1f8c1a7e11"
  @bucket_id "0b6d9f0e-2f43-4c1a-8f5e-3f6b6e0d9a22"
  @nas "dest:" <> @nas_id
  @bucket "dest:" <> @bucket_id

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_obs_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    original = Application.get_env(:kiln_cms, Backups, [])

    Application.put_env(
      :kiln_cms,
      Backups,
      Keyword.merge(original,
        enabled: true,
        dir: dir,
        media_dir: nil,
        keep_days: 14,
        rclone_remote: nil
      )
    )

    on_exit(fn ->
      File.rm_rf!(dir)
      Application.put_env(:kiln_cms, Backups, original)
      Application.delete_env(:kiln_cms, KilnCMSWeb.OverviewLive)
    end)

    %{dir: dir}
  end

  defp authed_user(role) do
    email = "obs-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp overview(conn, role \\ :admin) do
    {:ok, lv, html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(authed_user(role))
      |> live(~p"/editor/overview")

    {lv, html}
  end

  defp seed_manifest!(dir, overrides) do
    :ok =
      Manifest.write(
        dir,
        struct(
          %Manifest{
            started_at: DateTime.utc_now(),
            finished_at: DateTime.utc_now(),
            trigger: "cron",
            ok: true,
            artifacts: [
              %{kind: "db", path: "db/kiln-db-20260805-031700.dump", bytes: 2048, verified: true}
            ]
          },
          overrides
        )
      )
  end

  # The stored NAS and Bucket, enabled.
  defp configure_destinations! do
    for {id, name, position} <- [{@nas_id, "NAS", 1}, {@bucket_id, "Bucket", 2}] do
      Ash.Seed.seed!(Backups.DestinationConfig, %{
        id: id,
        name: name,
        kind: "local",
        settings: %{},
        enabled: true,
        position: position
      })
    end
  end

  # An in-app backup an hour ago, copied to NAS and to Bucket as `bucket`
  # says (`:ok` or `:failed`).
  defp offsite_run!(bucket) do
    configure_destinations!()
    at = DateTime.add(DateTime.utc_now(), -3600, :second)
    stamp = Backups.Artifact.stamp(at)
    bucket_status = Atom.to_string(bucket)

    run =
      Backups.start_run!(
        %{stamp: stamp, trigger: "manual", components: [:db], started_at: at},
        actor: Backups.system()
      )

    Backups.finish_run!(
      run,
      %{
        artifacts: [
          %{
            kind: :db,
            name: "kiln-db-#{stamp}.dump",
            bytes: 2048,
            verified: true,
            destinations: %{
              "local" => %{"status" => "ok"},
              @nas => %{"status" => "ok"},
              @bucket => %{"status" => bucket_status}
            }
          }
        ],
        destinations: [
          %{key: @nas, kind: "local", label: "NAS", status: :ok},
          %{key: @bucket, kind: "local", label: "Bucket", status: bucket}
        ],
        offsite_status: if(bucket == :ok, do: :complete, else: :partial)
      },
      actor: Backups.system()
    )
  end

  defp fact(lv, scope, key, text),
    do: has_element?(lv, ~s|#{scope} [data-role=backup-fact][data-fact="#{key}"]|, text)

  describe "the quiet line under the grid" do
    test "a fresh backup: the schedule, the last verified backup and the off-site copy, no strip",
         %{conn: conn, dir: dir} do
      seed_manifest!(dir, [])
      {lv, html} = overview(conn)

      assert fact(lv, "#overview-backup-status", "schedule", "No in-app schedule")

      assert fact(
               lv,
               "#overview-backup-status",
               "verified",
               "Last verified backup less than a minute ago"
             )

      assert fact(lv, "#overview-backup-status", "offsite", "No off-site copy recorded")

      assert has_element?(
               lv,
               "#overview-backup-status a[data-role=open-backups][href='/editor/backups']"
             )

      # Still no green banner: no strip, and the line is not one.
      refute html =~ "overview-backup-warning"
      refute has_element?(lv, "#overview-backup-setup")
      refute has_element?(lv, "#overview-backup-status.border")
    end

    test "a complete off-site copy is a count, never a destination's name or key", %{conn: conn} do
      offsite_run!(:ok)
      {lv, _html} = overview(conn)

      assert fact(lv, "#overview-backup-status", "offsite", "Copied off-site to 2 destinations")
      line = lv |> element("#overview-backup-status") |> render()
      refute line =~ "NAS"
      refute line =~ "Bucket"
      refute line =~ @nas_id
    end

    test "an editor and an org admin who isn't a platform admin never see it",
         %{conn: conn, dir: dir} do
      seed_manifest!(dir, [])

      {lv, _html} = overview(conn, :editor)
      refute has_element?(lv, "#overview-backup-status")

      user = authed_user(:editor)

      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        user_id: user.id,
        organization_id: KilnCMS.Accounts.default_org_id(),
        role: :admin
      })

      {:ok, lv, _html} =
        conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> AshAuthentication.Plug.Helpers.store_in_session(user)
        |> live(~p"/editor/overview")

      refute has_element?(lv, "#overview-backup-status")
      refute has_element?(lv, "[data-role=backup-facts]")
    end
  end

  describe "the quiet line's setup link (#3847)" do
    # What `Setup.read_input/2` returns, over a status with one component
    # (`db`) scheduled and verified, an hour from its next run.
    defp setup_read(attrs) do
      now = DateTime.utc_now()

      %{
        status: %{
          configured?: true,
          available?: true,
          reason: nil,
          expected: [:db],
          components: %{
            db: %{
              last_good: %{at: now},
              last_attempt: nil,
              next_at: DateTime.add(now, 3600),
              stale?: false,
              failed?: false
            }
          },
          stale?: false,
          failed?: false,
          scheduler_enabled?: true,
          schedules: :none,
          offsite: %{state: :none},
          destinations_stale: [],
          retention: []
        },
        cron: %{db: {:ok, false}},
        destinations: [],
        env_remote?: false,
        in_flight: nil
      }
      |> Map.merge(attrs)
    end

    defp stub_setup_read(fun),
      do: Application.put_env(:kiln_cms, KilnCMSWeb.OverviewLive, setup_reader: fun)

    defp setup_link?(lv),
      do:
        has_element?(
          lv,
          ~s|#overview-backup-status a[data-role=open-setup][href="/editor/backups/setup"]|,
          "Finish setting up backups"
        )

    test "protected: no link", %{conn: conn, dir: dir} do
      seed_manifest!(dir, [])
      stub_setup_read(fn _user -> setup_read(%{env_remote?: true}) end)
      {lv, _html} = overview(conn)
      render_async(lv, 2_000)

      refute setup_link?(lv)
      assert has_element?(lv, "#overview-backup-status a[data-role=open-backups]")
    end

    test "no off-site destination (local only): the link", %{conn: conn, dir: dir} do
      seed_manifest!(dir, [])
      stub_setup_read(fn _user -> setup_read(%{}) end)
      {lv, _html} = overview(conn)
      render_async(lv, 2_000)

      assert setup_link?(lv)
    end

    test "an untested stored destination: the link", %{conn: conn, dir: dir} do
      seed_manifest!(dir, [])
      row = %{kind: "local", enabled: true, last_test_ok: nil, position: 1, name: "NAS"}
      stub_setup_read(fn _user -> setup_read(%{destinations: [row]}) end)
      {lv, _html} = overview(conn)
      render_async(lv, 2_000)

      assert setup_link?(lv)
    end

    test "the real read, as the admin: no schedule and nothing off-site is the link",
         %{conn: conn, dir: dir} do
      seed_manifest!(dir, [])
      {lv, _html} = overview(conn)
      render_async(lv, 2_000)

      assert setup_link?(lv)
    end

    test "a read that times out leaves the plain line", %{conn: conn, dir: dir} do
      seed_manifest!(dir, [])

      Application.put_env(:kiln_cms, KilnCMSWeb.OverviewLive,
        setup_timeout_ms: 0,
        setup_reader: fn _user -> Process.sleep(:infinity) end
      )

      {lv, _html} = overview(conn)
      render_async(lv, 2_000)

      refute setup_link?(lv)
      assert has_element?(lv, "#overview-backup-status a[data-role=open-backups]")
    end

    test "a read that crashes leaves the plain line", %{conn: conn, dir: dir} do
      seed_manifest!(dir, [])
      stub_setup_read(fn _user -> raise "manifest unreadable" end)
      {lv, _html} = overview(conn)
      render_async(lv, 2_000)

      refute setup_link?(lv)
      assert has_element?(lv, "#overview-backup-status")
    end

    test "nobody but a platform admin with the quiet line is read for",
         %{conn: conn, dir: dir} do
      test_pid = self()

      stub_setup_read(fn _user ->
        send(test_pid, :setup_read)
        setup_read(%{})
      end)

      # The strip, not the quiet line: never backed up.
      {lv, _html} = overview(conn)
      render_async(lv, 2_000)
      refute setup_link?(lv)

      seed_manifest!(dir, [])
      {lv, _html} = overview(conn, :editor)
      render_async(lv, 2_000)
      refute has_element?(lv, "[data-role=open-setup]")

      refute_received :setup_read
    end
  end

  describe "in the strips" do
    test "never backed up: the setup strip says so, and the quiet line is gone", %{conn: conn} do
      {lv, _html} = overview(conn)

      assert fact(lv, "#overview-backup-setup", "verified", "No verified backup yet")
      assert has_element?(lv, ~s|#overview-backup-setup [data-fact="verified"][data-ok="false"]|)
      assert fact(lv, "#overview-backup-setup", "schedule", "No in-app schedule")
      # Nothing off-site is waiting for a copy: nothing to fix there yet.
      refute has_element?(lv, "#overview-backup-setup a[data-role=open-destinations]")
      refute has_element?(lv, "#overview-backup-status")
    end

    test "a failed backup: the alarm strip carries the facts", %{conn: conn, dir: dir} do
      seed_manifest!(dir, ok: false)
      {lv, _html} = overview(conn)

      assert fact(lv, "#overview-backup-warning", "verified", "No verified backup yet")
      assert fact(lv, "#overview-backup-warning", "offsite", "No off-site copy recorded")
      refute has_element?(lv, "#overview-backup-status")
    end

    test "a partial off-site copy: marked, counted, and a link to the Destinations tab",
         %{conn: conn} do
      offsite_run!(:failed)
      {lv, _html} = overview(conn)

      assert fact(
               lv,
               "#overview-backup-warning",
               "offsite",
               "Copied off-site to 1 of 2 destinations"
             )

      assert has_element?(lv, ~s|#overview-backup-warning [data-fact="offsite"][data-ok="false"]|)

      assert has_element?(
               lv,
               "#overview-backup-warning a[data-role=open-destinations][href='/editor/backups/destinations']"
             )

      facts = lv |> element("#overview-backup-warning [data-role=backup-facts]") |> render()
      refute facts =~ "Bucket"
      refute facts =~ @bucket_id
      refute has_element?(lv, "#overview-backup-status")
    end
  end

  describe "status_facts/1" do
    defp status(overrides) do
      Map.merge(
        %{
          expected: [:db],
          components: %{db: component([])},
          schedules: :none,
          offsite: %{state: :none},
          destinations_stale: []
        },
        Map.new(overrides)
      )
    end

    defp component(overrides) do
      Map.merge(
        %{last_good: nil, next_at: nil, stale?: false, failed?: false, never?: true},
        Map.new(overrides)
      )
    end

    defp texts(status), do: Map.new(BackupComponents.status_facts(status), &{&1.key, &1})

    test "the schedule: every component scheduled, one not, paused, unreadable" do
      soon = DateTime.add(DateTime.utc_now(), 2 * 3600 + 60, :second)

      assert %{text: "Next backup in 2 hours", ok?: true} =
               texts(status(components: %{db: component(next_at: soon)})).schedule

      assert %{text: "Next backup in 2 hours; media isn't scheduled here", ok?: false} =
               texts(
                 status(
                   expected: [:db, :media],
                   components: %{db: component(next_at: soon), media: component([])}
                 )
               ).schedule

      paused = [%{schedule: %{enabled: true}}]

      assert %{text: "The in-app schedule isn't running here", ok?: false} =
               texts(status(schedules: paused)).schedule

      assert %{ok?: false} = texts(status(schedules: :unreadable)).schedule
      assert %{ok?: nil} = texts(status([])).schedule
    end

    test "the last verified backup is the oldest component's, and names one with none" do
      now = DateTime.utc_now()
      recent = component(last_good: %{at: DateTime.add(now, -3600, :second)}, never?: false)
      older = component(last_good: %{at: DateTime.add(now, -3 * 86_400, :second)}, never?: false)

      assert %{text: "Last verified backup 3 days ago", ok?: true} =
               texts(status(expected: [:db, :media], components: %{db: recent, media: older})).verified

      assert %{text: "No verified media backup yet", ok?: false} =
               texts(
                 status(expected: [:db, :media], components: %{db: recent, media: component([])})
               ).verified

      assert %{ok?: false} =
               texts(status(components: %{db: %{recent | stale?: true}})).verified
    end

    test "off-site: a stale destination isn't ok, and a removed failed one says nothing" do
      assert %{ok?: false} =
               texts(status(destinations_stale: [%{key: "env"}], offsite: %{state: :none})).offsite

      gone = %{state: :partial, ok: 1, total: 2, failed: [], gone: [%{key: @bucket}]}
      assert %{ok?: nil} = texts(status(offsite: gone)).offsite

      assert %{text: "Not copied off-site", ok?: false} =
               texts(status(offsite: %{state: :failed, failed: [%{key: @bucket}], gone: []})).offsite

      assert %{ok?: false} = texts(status(offsite: %{state: :unknown})).offsite
    end
  end
end
