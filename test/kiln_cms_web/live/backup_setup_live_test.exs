defmodule KilnCMSWeb.BackupSetupLiveTest do
  @moduledoc """
  The backup setup page (`/editor/backups/setup`, part of #2231): platform
  admins only, at every callback; each step's state from what the server
  reads, the same after a reload; the schedule presets; the hand-off to the
  Destinations tab and "Not now"; Test; Back up now's refusals; and the
  shared-origin refusals.

  `async: false`: the backup config, the default time zone and this page's
  status reader are VM-wide `Application` env.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log
  @moduletag :tmp_dir

  import KilnCMS.Test.BackupSchedules, only: [user: 1, site_admin: 0, platform_admin: 0]
  import KilnCMS.Test.BackupDestinations, only: [destination!: 2]
  import Phoenix.LiveViewTest

  alias KilnCMS.Backups
  alias KilnCMSWeb.BackupSetupLive

  @path "/editor/backups/setup"
  @refused "That&#39;s off while the console shares its address"

  setup %{tmp_dir: tmp} do
    backups = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    events = Application.get_env(:kiln_cms, KilnCMS.Events)

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups, backups)
      Application.delete_env(:kiln_cms, BackupSetupLive)

      if events,
        do: Application.put_env(:kiln_cms, KilnCMS.Events, events),
        else: Application.delete_env(:kiln_cms, KilnCMS.Events)
    end)

    put_backups(
      enabled: true,
      dir: Path.join(tmp, "backups"),
      media_dir: nil,
      rclone_remote: nil,
      local_destination_roots: []
    )

    %{tmp: tmp}
  end

  defp put_backups(opts) do
    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(Application.get_env(:kiln_cms, KilnCMS.Backups, []), opts)
    )
  end

  # `Backups.status/0`, as this page sees it, replaced by `status` (merged
  # over a never-backed-up server's). The cron and destination reads stay
  # real.
  defp stub_status(attrs) do
    status = fake_status(attrs)
    Application.put_env(:kiln_cms, BackupSetupLive, status_reader: fn -> status end)
  end

  defp fake_status(attrs) do
    Map.merge(
      %{
        configured?: true,
        available?: true,
        reason: nil,
        expected: [:db],
        components: %{db: component()},
        stale?: true,
        failed?: false,
        scheduler_enabled?: true,
        scheduler_cron: :on,
        schedules: :none,
        next_at: nil,
        offsite: %{state: :none},
        destinations_stale: [],
        retention: []
      },
      attrs
    )
  end

  defp component(attrs \\ %{}),
    do:
      Map.merge(
        %{last_good: nil, last_attempt: nil, next_at: nil, stale?: true, failed?: false},
        attrs
      )

  defp scheduled, do: %{db: component(%{next_at: DateTime.add(DateTime.utc_now(), 3600)})}

  defp verified,
    do: %{
      db:
        component(%{
          next_at: DateTime.add(DateTime.utc_now(), 3600),
          last_good: %{at: DateTime.utc_now()},
          stale?: false
        })
    }

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(signed_in(user))
  end

  defp signed_in(user) do
    strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => to_string(user.email), "password" => "password123456"},
        []
      )

    user
  end

  # Mounted, with the first read landed.
  defp mount(conn, user \\ platform_admin(), path \\ @path) do
    {:ok, lv, _html} = conn |> log_in(user) |> live(path)
    render_async(lv, 2_000)
    lv
  end

  defp demote(lv, admin) do
    :sys.replace_state(lv.pid, fn state ->
      update_in(
        state.socket,
        &Phoenix.Component.assign(&1, :current_user, %{admin | role: :editor})
      )
    end)
  end

  defp schedules, do: Backups.list_backup_schedules!(actor: Backups.system())

  defp state_of(lv, key) do
    [state] =
      Regex.run(~r/id="setup-step-#{key}"[^>]*data-state="(\w+)"/, render(lv),
        capture: :all_but_first
      )

    state
  end

  defp second_org! do
    Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
      name: "Second #{System.unique_integer([:positive])}",
      slug: "setup-#{System.unique_integer([:positive])}",
      status: :active
    })
  end

  describe "who can use it" do
    test "anonymous is sent to sign in; an editor and a viewer are turned away", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, @path)

      for role <- [:editor, :viewer] do
        assert {:error, {:redirect, _}} = build_conn() |> log_in(user(role)) |> live(@path)
      end
    end

    test "an org admin who is not a platform admin is turned away by the page itself",
         %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/access-denied?needs=platform"}}} =
               conn |> log_in(site_admin()) |> live(@path)
    end

    test "a platform admin gets the page, with Skip setup leading to the Backups tab",
         %{conn: conn} do
      lv = mount(conn)

      assert has_element?(lv, "h1", "Set up backups")
      assert has_element?(lv, "#setup-skip[href='/editor/backups']")
      assert has_element?(lv, "#setup-steps")
      refute has_element?(lv, "#console-origin-notice")
    end
  end

  # Called directly: the question is what each callback does on its own
  # with a socket whose user is not (or no longer) a platform admin.
  describe "each callback refuses a socket that isn't a platform admin's" do
    setup do
      expired = %{
        role: :editor,
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
      }

      ref = make_ref()

      sockets =
        for user <- [%{role: :editor}, expired, site_admin()] do
          %Phoenix.LiveView.Socket{
            assigns: %{
              __changed__: %{},
              flash: %{},
              current_user: user,
              testing: MapSet.new(),
              progress_ref: ref,
              load_ref: ref,
              loading?: true,
              data: nil
            }
          }
        end

      %{sockets: sockets, ref: ref}
    end

    defp assert_denied({:noreply, socket}) do
      assert {:live, :redirect, %{to: "/access-denied?needs=platform"}} = socket.redirected
      assert socket.assigns.flash == %{}
    end

    test "mount and handle_params", %{sockets: sockets} do
      for socket <- sockets do
        assert {:ok, mounted} = BackupSetupLive.mount(%{}, %{}, socket)
        assert {:live, :redirect, %{to: "/access-denied?needs=platform"}} = mounted.redirected
        assert_denied(BackupSetupLive.handle_params(%{"step" => "test"}, @path, socket))
      end
    end

    test "every event, and nothing is written", %{sockets: sockets} do
      params = %{"preset" => "daily", "id" => Ecto.UUID.generate()}

      for socket <- sockets, event <- ~w(preset cron refresh test backup_now) do
        assert_denied(BackupSetupLive.handle_event(event, params, socket))
      end

      assert schedules() == []
    end

    test "every async result and message", %{sockets: sockets, ref: ref} do
      for socket <- sockets do
        assert_denied(BackupSetupLive.handle_async(:load, {:ok, %{}}, socket))
        assert_denied(BackupSetupLive.handle_async(:load, {:exit, :boom}, socket))
        assert_denied(BackupSetupLive.handle_async({:test, "x"}, {:ok, {:ok, %{}}}, socket))
        assert_denied(BackupSetupLive.handle_info({:load_timeout, ref}, socket))
        assert_denied(BackupSetupLive.handle_info(:poll, socket))
        assert_denied(BackupSetupLive.handle_info({:kiln_backup_progress, 1, %{}}, socket))
        assert_denied(BackupSetupLive.handle_info({:progress_reload, ref}, socket))
      end
    end

    test "a connected page whose admin lost the role is sent away on the next click", %{
      conn: conn
    } do
      admin = platform_admin()

      for event <- ~w(preset cron refresh test backup_now) do
        lv = mount(conn, admin)
        demote(lv, admin)

        assert {:error, {:live_redirect, %{to: "/access-denied?needs=platform"}}} =
                 render_click(lv, event, %{"preset" => "daily", "id" => Ecto.UUID.generate()})
      end

      assert schedules() == []
    end

    test "a read still out when the admin lost the role is not applied", %{conn: conn} do
      admin = platform_admin()
      test = self()

      Application.put_env(:kiln_cms, BackupSetupLive,
        status_reader: fn ->
          send(test, {:reading, self()})

          receive do
            :go -> fake_status(%{})
          end
        end
      )

      {:ok, lv, _html} = conn |> log_in(admin) |> live(@path)
      assert_receive {:reading, task}
      demote(lv, admin)
      send(task, :go)

      assert_redirect(lv, "/access-denied?needs=platform")
    end

    test "a progress message after the admin lost the role sends them away", %{conn: conn} do
      admin = platform_admin()
      lv = mount(conn, admin)
      demote(lv, admin)

      send(lv.pid, {:kiln_backup_progress, 1, %{}})
      assert_redirect(lv, "/access-denied?needs=platform")
    end
  end

  describe "the steps" do
    test "a server never backed up starts at the schedule, the rest to do", %{conn: conn} do
      stub_status(%{})
      lv = mount(conn)

      assert has_element?(lv, "#setup-step-schedule[data-state=current] a[aria-current=step]")
      assert state_of(lv, :destination) == "todo"
      assert state_of(lv, :test) == "todo"
      assert state_of(lv, :backup) == "todo"
      assert has_element?(lv, "#setup-panel[data-step=schedule]")
      assert has_element?(lv, "#setup-progress", "Step 1 of 4: Schedule")
      assert has_element?(lv, "#setup-preset-daily")
      # No media directory: only the one preset.
      refute has_element?(lv, "#setup-preset-split")
    end

    test "a schedule that can fire moves the current step on, and a reload agrees", %{
      conn: conn
    } do
      stub_status(%{components: scheduled(), next_at: DateTime.add(DateTime.utc_now(), 3600)})
      admin = platform_admin()

      for conn <- [conn, build_conn()] do
        lv = mount(conn, admin)

        assert state_of(lv, :schedule) == "done"
        assert has_element?(lv, "#setup-step-destination[data-state=current]")
        assert has_element?(lv, "#setup-panel[data-step=destination]")
      end
    end

    test "while the scheduler is off, a schedule doesn't count, and the page says why", %{
      conn: conn
    } do
      stub_status(%{
        scheduler_enabled?: false,
        scheduler_cron: :off,
        schedules: [%{schedule: %{enabled: true}, next_at: nil}]
      })

      lv = mount(conn)

      assert state_of(lv, :schedule) == "current"
      assert has_element?(lv, "#setup-schedule [data-role=reason]", "KILN_BACKUP_SCHEDULER_CRON")
      # An enabled schedule exists: no preset to add a second.
      refute has_element?(lv, "#setup-preset-daily")
    end

    test "?step= shows that step's panel; anything else is the current one", %{conn: conn} do
      stub_status(%{})
      admin = platform_admin()

      lv = mount(conn, admin, @path <> "?step=backup")
      assert has_element?(lv, "#setup-panel[data-step=backup]")
      assert has_element?(lv, "#setup-step-schedule a[aria-current=step]")

      lv = mount(build_conn(), admin, @path <> "?step=../../evil")
      assert has_element?(lv, "#setup-panel[data-step=schedule]")
    end

    test "a read that doesn't land in time says so", %{conn: conn} do
      Application.put_env(:kiln_cms, BackupSetupLive,
        load_timeout_ms: 0,
        status_reader: fn -> Process.sleep(:infinity) end
      )

      {:ok, lv, _html} = conn |> log_in(platform_admin()) |> live(@path)

      eventually(lv, "read where backups stand. Reload")

      refute has_element?(lv, "#setup-steps")
    end

    test "every step done and the alarm quiet says protected", %{conn: conn} do
      stub_status(%{components: verified(), stale?: false})
      put_backups(rclone_remote: ":local:/tmp/kiln-setup-remote")
      lv = mount(conn)

      for key <- ~w(schedule destination test backup), do: assert(state_of(lv, key) == "done")
      assert has_element?(lv, "#setup-done[data-protected=yes]")
      assert has_element?(lv, "#setup-progress", "Backups are set up.")
    end

    test "every step done but a stale component is not protected", %{conn: conn} do
      stub_status(%{components: verified(), stale?: true})
      put_backups(rclone_remote: ":local:/tmp/kiln-setup-remote")
      lv = mount(conn)

      refute has_element?(lv, "#setup-done")
      assert has_element?(lv, "#setup-alarm")
    end

    # The Backups tab alarms on skipped or stopped retention (#2487), so
    # this page doesn't say protected then either.
    test "every step done but retention skipped is not protected", %{conn: conn} do
      notice = %{scope: :local, outcome: :skipped, at: DateTime.utc_now(), reason: "disk"}
      stub_status(%{components: verified(), stale?: false, retention: [notice]})
      put_backups(rclone_remote: ":local:/tmp/kiln-setup-remote")
      lv = mount(conn)

      for key <- ~w(schedule destination test backup), do: assert(state_of(lv, key) == "done")
      refute has_element?(lv, "#setup-done")
      assert has_element?(lv, "#setup-alarm")
    end
  end

  describe "the schedule presets" do
    test "Daily adds one schedule as the admin; a second click adds none", %{conn: conn} do
      lv = mount(conn)

      assert render_click(lv, "preset", %{"preset" => "daily"}) =~ "Schedule added."

      assert [schedule] = schedules()
      assert schedule.components == [:db]
      assert schedule.interval == :daily
      assert schedule.time_of_day == ~T[03:00:00]
      assert schedule.keep_days == 14
      assert schedule.enabled

      html = render_click(lv, "preset", %{"preset" => "daily"})
      assert html =~ "A backup schedule is already on"
      assert length(schedules()) == 1
    end

    test "Split adds the database daily and the media weekly", %{conn: conn, tmp: tmp} do
      media = Path.join(tmp, "media")
      File.mkdir_p!(media)
      put_backups(media_dir: media)

      lv = mount(conn)
      assert has_element?(lv, "#setup-preset-split")
      render_click(lv, "preset", %{"preset" => "split"})

      assert [db, files] = Enum.sort_by(schedules(), &(&1.interval != :daily))
      assert {db.components, db.interval, db.keep_days} == {[:db], :daily, 14}
      assert {files.components, files.interval, files.keep_days} == {[:media], :weekly, 28}
    end

    test "a preset the resource refuses says why" do
      admin = platform_admin()

      error =
        Ash.Error.Invalid.exception(
          errors: [
            Ash.Error.Changes.InvalidAttribute.exception(field: :keep_days, message: "too short")
          ]
        )

      assert BackupSetupLive.schedule_error(error, admin) =~ "add the schedule: "
      assert BackupSetupLive.schedule_error(error, admin) =~ "too short"
    end

    test "a policy refusal is the console-origin flash only while the origin is shared" do
      admin = platform_admin()
      forbidden = Ash.Error.Forbidden.exception([])

      assert BackupSetupLive.schedule_error(forbidden, admin) =~ "Only a platform admin"

      second_org!()

      assert BackupSetupLive.schedule_error(forbidden, admin) ==
               KilnCMSWeb.BackupComponents.console_origin_flash()
    end

    test "a split preset refused after the database schedule says that one was kept" do
      admin = platform_admin()
      forbidden = Ash.Error.Forbidden.exception([])

      assert BackupSetupLive.preset_error(0, forbidden, admin) ==
               BackupSetupLive.schedule_error(forbidden, admin)

      flash = BackupSetupLive.preset_error(1, forbidden, admin)
      assert flash =~ "The database schedule was added and kept"
      assert flash =~ "Add the files schedule on the Schedule tab."
      assert flash =~ BackupSetupLive.schedule_error(forbidden, admin)
    end

    test "an unknown preset does nothing", %{conn: conn} do
      lv = mount(conn)
      render_click(lv, "preset", %{"preset" => "hourly"})
      assert schedules() == []
    end

    test "I use host cron explains, and is done only with a recent cron backup", %{conn: conn} do
      lv = mount(conn)

      lv |> element("#setup-cron") |> render_click()
      assert has_element?(lv, "#setup-cron-guidance", "scripts/backup.sh")
      assert state_of(lv, :schedule) == "current"

      Ash.Seed.seed!(KilnCMS.Backups.Run, %{
        stamp: "20261210-031700",
        status: :succeeded,
        origin: :imported,
        trigger: "cron",
        components: [:db],
        started_at: DateTime.add(DateTime.utc_now(), -86_400)
      })

      lv |> element("#setup-cron-check") |> render_click()
      render_async(lv, 2_000)

      assert state_of(lv, :schedule) == "done"
      # The panel moved on to the next step; the schedule's says what did it.
      assert has_element?(lv, "#setup-panel[data-step=destination]")
      render_patch(lv, @path <> "?step=schedule")
      assert has_element?(lv, "#setup-schedule [data-role=done]", "Host cron backed up")
    end

    test "a cron run older than 8 days doesn't count", %{conn: conn} do
      Ash.Seed.seed!(KilnCMS.Backups.Run, %{
        stamp: "20261101-031700",
        status: :succeeded,
        origin: :imported,
        trigger: "cron",
        components: [:db],
        started_at: DateTime.add(DateTime.utc_now(), -9 * 86_400)
      })

      lv = mount(conn)
      assert state_of(lv, :schedule) == "current"
    end
  end

  describe "the off-site steps" do
    test "each offered kind links to the Destinations form, with return=setup", %{conn: conn} do
      stub_status(%{components: scheduled()})
      lv = mount(conn)

      assert has_element?(
               lv,
               "#setup-add-fake[href='/editor/backups/destinations?new=fake&return=setup']"
             )

      # Local is offered only where BACKUP_LOCAL_DESTINATION_ROOTS allows.
      refute has_element?(lv, "#setup-add-local")
    end

    test "Not now skips the destination and its test, with a warning, and keeps across steps",
         %{conn: conn} do
      stub_status(%{components: scheduled()})
      lv = mount(conn)

      lv |> element("#setup-offsite-later") |> render_click()
      assert_patch(lv, @path <> "?offsite=later&step=destination")

      assert state_of(lv, :destination) == "skipped"
      assert state_of(lv, :test) == "skipped"
      assert has_element?(lv, "#setup-step-backup a[aria-current=step]")
      assert has_element?(lv, "#setup-local-only", "this server only")
      assert has_element?(lv, "#setup-step-backup a[href*='offsite=later']")

      # Only the literal "later" counts.
      lv = mount(build_conn(), platform_admin(), @path <> "?offsite=sometime")
      assert state_of(lv, :destination) == "current"
    end

    test "BACKUP_RCLONE_REMOTE is a destination that needs no test", %{conn: conn} do
      stub_status(%{components: scheduled()})
      put_backups(rclone_remote: ":local:/tmp/kiln-setup-remote")
      lv = mount(conn)

      assert state_of(lv, :destination) == "done"
      assert state_of(lv, :test) == "done"
      refute render(lv) =~ "kiln-setup-remote"
    end

    test "an enabled destination is tested from the page, one test at a time", %{conn: conn} do
      stub_status(%{components: scheduled()})
      admin = platform_admin()
      row = destination!(%{name: "Offsite fake"}, admin)
      lv = mount(conn, admin)

      assert state_of(lv, :destination) == "done"
      assert has_element?(lv, "#setup-step-test[data-state=current]")
      assert has_element?(lv, "#setup-dest-#{row.id} [data-role=last-test]", "Not tested yet")

      lv |> element("#setup-test-#{row.id}") |> render_click()
      render_async(lv, 2_000)
      render_async(lv, 2_000)

      assert render(lv) =~ "Offsite fake: the test passed"
      assert state_of(lv, :test) == "done"
    end

    test "a disabled destination is not a destination", %{conn: conn} do
      stub_status(%{components: scheduled()})
      admin = platform_admin()
      destination!(%{enabled: false}, admin)
      lv = mount(conn, admin)

      assert state_of(lv, :destination) == "current"

      assert has_element?(
               lv,
               "#setup-open-destinations[href='/editor/backups/destinations?return=setup']"
             )
    end
  end

  describe "the first backup" do
    test "Back up now is off, and refused, while backups are turned off here", %{conn: conn} do
      put_backups(enabled: false)
      lv = mount(conn)

      assert has_element?(lv, "#setup-step-schedule[data-state=current]")
      lv = mount(build_conn(), platform_admin(), @path <> "?step=backup")

      assert has_element?(lv, "#setup-backup-now[disabled]")
      assert has_element?(lv, "#setup-backup [data-role=reason]", "BACKUP_ENABLED")
      assert render_click(lv, "backup_now", %{}) =~ "In-app backups are turned off"
    end

    test "a verified backup of every part is done", %{conn: conn} do
      stub_status(%{components: verified(), stale?: false})
      lv = mount(conn, platform_admin(), @path <> "?step=backup")

      assert state_of(lv, :backup) == "done"
      assert has_element?(lv, "#setup-backup [data-role=done]", "Database")
      refute has_element?(lv, "#setup-backup-now")
    end
  end

  describe "while the console shares an origin" do
    test "the notice is up front, and every write is refused with its flash", %{conn: conn} do
      stub_status(%{})
      admin = platform_admin()
      row = destination!(%{}, admin)
      second_org!()
      lv = mount(conn, admin)

      assert has_element?(lv, "#console-origin-notice", "Back up now are off")
      assert has_element?(lv, "#setup-preset-daily[disabled]")

      for {event, params} <- [
            {"preset", %{"preset" => "daily"}},
            {"test", %{"id" => row.id}},
            {"backup_now", %{}}
          ] do
        assert render_click(lv, event, params) =~ @refused
      end

      assert schedules() == []
      assert is_nil(Backups.get_backup_destination!(row.id, actor: admin).last_tested_at)
    end

    # Each write's own path refuses under a shared origin with the same
    # flash, so the flash alone can't tell the page's gate ran. The notice
    # can: only the gate sets it after the mount (a reload leaves it alone).
    test "a second organization added after the mount is asked about at each click" do
      stub_status(%{})
      admin = platform_admin()
      row = destination!(%{}, admin)

      views =
        for {event, params} <- [
              {"preset", %{"preset" => "daily"}},
              {"test", %{"id" => row.id}},
              {"backup_now", %{}}
            ] do
          lv = mount(build_conn(), admin, @path)
          refute has_element?(lv, "#console-origin-notice")
          {lv, event, params}
        end

      second_org!()

      for {lv, event, params} <- views do
        assert render_click(lv, event, params) =~ @refused
        assert has_element?(lv, "#console-origin-notice"), "#{event} skipped the origin gate"
      end

      assert schedules() == []
      assert is_nil(Backups.get_backup_destination!(row.id, actor: admin).last_tested_at)
    end

    test "no Add links are offered", %{conn: conn} do
      stub_status(%{components: scheduled()})
      second_org!()
      lv = mount(conn)

      refute has_element?(lv, "#setup-add-fake")
      assert has_element?(lv, "#setup-offsite-later")
    end
  end
end
