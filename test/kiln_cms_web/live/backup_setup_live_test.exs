defmodule KilnCMSWeb.BackupSetupLiveTest do
  @moduledoc """
  The backup setup page (`/editor/backups/setup`, part of #2231): platform
  admins only, at every callback; each step's state from what the server
  reads, the same after a reload; the schedule presets; the hand-off to the
  Destinations tab and "Not now"; Test; Back up now's refusals; and the
  shared-origin refusals; and the encryption step (#3824): a key generated
  here is shown once, never sent back, and dropped on Continue.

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
  alias KilnCMS.Backups.Crypt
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
    put_live(status_reader: fn -> status end)
  end

  # This node's backup encryption, as this page sees it (`Setup.encryption/0`
  # replaced): ML-KEM on and encryption off unless `attrs` says otherwise.
  defp stub_encryption(attrs) do
    encryption = Map.merge(%{mode: :off, key_ids: [], ml_kem?: true}, attrs)
    put_live(encryption_reader: fn -> encryption end)
  end

  defp put_live(opts) do
    Application.put_env(
      :kiln_cms,
      BackupSetupLive,
      Keyword.merge(Application.get_env(:kiln_cms, BackupSetupLive, []), opts)
    )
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

      for socket <- sockets,
          event <-
            ~w(preset cron refresh test backup_now generate_key key_saved check_recipient copied) do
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

      for event <- ~w(preset cron refresh test backup_now generate_key) do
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
    test "a backup plugin that doesn't answer is left out of the kinds, not waited for (#4043)",
         %{conn: conn} do
      alias KilnCMS.Test.MuteDestinations
      alias KilnCMS.Test.MuteDestinations.{Chatty, Mute}

      MuteDestinations.install!([Chatty, Mute])
      lv = mount(conn, platform_admin(), @path <> "?step=destination")
      assert render(lv) =~ "The chatty_test store"
      assert render(lv) =~ "The mute_test store"

      for mode <- [:sleep, :raise] do
        MuteDestinations.mute!(Mute, :kind, mode)
        lv = mount(build_conn(), platform_admin(), @path <> "?step=destination")
        assert render(lv) =~ "The chatty_test store"
        refute render(lv) =~ "The mute_test store"
      end
    end

    test "a server never backed up starts at the schedule, the rest to do", %{conn: conn} do
      stub_status(%{})
      lv = mount(conn)

      assert has_element?(lv, "#setup-step-schedule[data-state=current] a[aria-current=step]")
      assert state_of(lv, :destination) == "todo"
      assert state_of(lv, :test) == "todo"
      assert state_of(lv, :backup) == "todo"
      assert has_element?(lv, "#setup-panel[data-step=schedule]")
      assert has_element?(lv, "#setup-progress", "Step 1 of 5: Schedule")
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

  describe "the encryption step" do
    @secret "AGE-SECRET-KEY"

    defp encryption_lv(conn, attrs \\ %{}) do
      stub_status(%{})
      stub_encryption(attrs)
      mount(conn, platform_admin(), @path <> "?step=encryption")
    end

    defp generate(lv) do
      html = render_click(lv, "generate_key", %{})

      [identity_file] =
        Regex.run(~r/<textarea id="setup-key-text"[^>]*>([^<]*)</, html, capture: :all_but_first)

      identity_file = String.trim_leading(identity_file, "\n")

      [recipient] =
        Regex.run(~r/# public key: (age1pq1[0-9a-z]+)/, identity_file, capture: :all_but_first)

      {identity_file, recipient}
    end

    defp assigns(lv), do: :sys.get_state(lv.pid).socket.assigns

    # config/test.exs logs warnings and up, and `capture_log`'s level can't
    # lower that. This module is `async: false`.
    defp debug_log(fun) do
      Logger.configure(level: :debug)
      ExUnit.CaptureLog.capture_log(fun)
    after
      Logger.configure(level: :warning)
    end

    test "off is recommended, never the current step, and explains itself", %{conn: conn} do
      lv = encryption_lv(conn)

      assert state_of(lv, :encryption) == "recommended"
      assert has_element?(lv, "#setup-step-schedule a[aria-current=step]")
      assert has_element?(lv, "#setup-panel[data-step=encryption]")
      assert has_element?(lv, "#setup-encryption [data-role=reason]", "Lose that key")
      assert has_element?(lv, "#setup-encryption-offline", "age-keygen -pq -o backup.key")
      assert has_element?(lv, "#setup-generate-key", "Generate a key here")
      refute has_element?(lv, "#setup-encryption-no-ml-kem")
    end

    test "Generate shows a parseable identity whose recipient and key id are shown with it",
         %{conn: conn} do
      lv = encryption_lv(conn)
      {identity_file, recipient} = generate(lv)

      assert {:ok, identity} = Crypt.parse_identity(identity_file)
      assert to_string(Crypt.to_recipient(identity)) == recipient
      short = identity |> Crypt.key_id() |> Crypt.short_key_id()
      assert has_element?(lv, "#setup-key-reveal [data-role=key-id]", short)
      assert has_element?(lv, "#setup-key-reveal[data-filename='kiln-backup-#{short}.key']")
      assert has_element?(lv, "#setup-key-reveal", "It won't be shown again")
      assert has_element?(lv, "#setup-key-reveal", "a lost connection")

      # The reveal is no form field: no name, inside no form.
      refute has_element?(lv, "form textarea#setup-key-text")
      refute has_element?(lv, "#setup-key-text[name]")
      # Redacted wherever the assigns are inspected.
      assert assigns(lv).key_reveal.identity_file =~ @secret
      everything = [limit: :infinity, printable_limit: :infinity]
      refute inspect(assigns(lv).key_reveal, everything) =~ @secret
      refute inspect(assigns(lv), everything) =~ @secret
    end

    test "a second Generate gives a different key", %{conn: conn} do
      lv = encryption_lv(conn)
      {first, first_recipient} = generate(lv)
      {second, second_recipient} = generate(lv)

      assert first != second
      assert first_recipient != second_recipient
    end

    # The admin saved the first key only: confirming the second with the
    # first one's tick would lose it, with every backup encrypted to it.
    test "a tick for an earlier key never confirms the one that replaced it", %{conn: conn} do
      lv = encryption_lv(conn)
      generate(lv)
      first_id = assigns(lv).key_reveal.key_id
      first_box = "#setup-key-saved-#{Crypt.short_key_id(first_id)}"
      assert has_element?(lv, first_box)

      generate(lv)
      second_id = assigns(lv).key_reveal.key_id
      # A new element, so the browser can't keep the old tick.
      refute has_element?(lv, first_box)
      assert has_element?(lv, "#setup-key-saved-#{Crypt.short_key_id(second_id)}")

      for params <- [%{"saved" => "true", "key_id" => first_id}, %{"saved" => "true"}] do
        assert render_submit(lv, "key_saved", params) =~ "Tick the box once the key is saved"
        assert assigns(lv).key_reveal.key_id == second_id
      end

      lv |> form("#setup-key-reveal form", %{"saved" => "true"}) |> render_submit()
      assert assigns(lv).key_reveal == nil
      assert assigns(lv).new_recipient.key_id == second_id
    end

    test "Continue without the box ticked is refused, and the key stays shown", %{conn: conn} do
      lv = encryption_lv(conn)
      generate(lv)

      html = lv |> form("#setup-key-reveal form") |> render_submit()

      assert html =~ "Tick the box once the key is saved"
      assert has_element?(lv, "#setup-key-text")
      refute has_element?(lv, "#setup-encryption-next")
    end

    test "Continue carries no secret, and drops the key from the page and the assigns",
         %{conn: conn} do
      lv = encryption_lv(conn)
      test = self()
      handler = "setup-continue-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:phoenix, :live_view, :handle_event, :start],
        fn _name, _measurements, %{event: event, params: params}, _config ->
          send(test, {:event, event, params})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      log =
        debug_log(fn ->
          {_identity_file, recipient} = generate(lv)

          short =
            recipient
            |> Crypt.parse_recipient()
            |> elem(1)
            |> Crypt.key_id()
            |> Crypt.short_key_id()

          html = lv |> form("#setup-key-reveal form", %{"saved" => "true"}) |> render_submit()

          assert_receive {:event, "key_saved", params}
          assert Map.keys(params) == ["key_id", "saved"]
          refute inspect(params) =~ @secret

          refute html =~ @secret
          refute has_element?(lv, "#setup-key-text")

          assert has_element?(
                   lv,
                   "#setup-encryption-next[data-mode=off] [data-role=key-id]",
                   short
                 )

          assert has_element?(lv, "#setup-new-recipient", recipient)

          assigns = assigns(lv)
          assert assigns.key_reveal == nil
          refute :erlang.term_to_binary(assigns) =~ @secret
        end)

      # LiveView's own event log was captured, so its silence means something.
      assert log =~ ~s(HANDLE EVENT "key_saved")
      refute log =~ @secret
    end

    test "Generate is refused while the console shares an origin", %{conn: conn} do
      second_org!()
      lv = encryption_lv(conn)

      assert has_element?(lv, "#setup-generate-key[disabled]")
      assert render_click(lv, "generate_key", %{}) =~ @refused
      refute has_element?(lv, "#setup-key-text")
      assert assigns(lv).key_reveal == nil
    end

    test "a node without ML-KEM explains, and offers no Generate", %{conn: conn} do
      lv = encryption_lv(conn, %{ml_kem?: false})

      assert state_of(lv, :encryption) == "recommended"
      assert has_element?(lv, "#setup-encryption-no-ml-kem", "stops it booting")
      assert has_element?(lv, "#setup-encryption-no-ml-kem a[href$='system-requirements.md']")
      refute has_element?(lv, "#setup-generate-key")

      assert render_click(lv, "generate_key", %{}) =~ "doesn&#39;t generate keys"
      refute has_element?(lv, "#setup-key-text")
      # Checking a recipient needs no ML-KEM, but setting it would stop the
      # boot: no instructions to follow.
      {:ok, identity} = Crypt.generate_identity()
      recipient = to_string(Crypt.to_recipient(identity))

      lv
      |> form("#setup-recipient-check", %{"recipient_or_secret" => recipient})
      |> render_change()

      assert has_element?(lv, "#setup-encryption-next", "Don't set it yet")
      refute has_element?(lv, "#setup-env-file")
      refute has_element?(lv, "#setup-env-inline")
    end

    test "Check a recipient shows its key id and the lines to set, and refuses a truncated one",
         %{conn: conn} do
      {:ok, identity} = Crypt.generate_identity()
      recipient = to_string(Crypt.to_recipient(identity))
      short = identity |> Crypt.key_id() |> Crypt.short_key_id()
      lv = encryption_lv(conn)

      lv
      |> form("#setup-recipient-check", %{"recipient_or_secret" => "  #{recipient}\n"})
      |> render_change()

      refute has_element?(lv, "#setup-recipient-error")
      assert has_element?(lv, "#setup-encryption-next [data-role=key-id]", short)
      assert has_element?(lv, "#setup-env-file", "BACKUP_ENCRYPTION_RECIPIENT_FILE=")
      assert has_element?(lv, "#setup-env-inline", "BACKUP_ENCRYPTION_RECIPIENT=" <> recipient)

      lv
      |> form("#setup-recipient-check", %{
        "recipient_or_secret" => String.slice(recipient, 0, 200)
      })
      |> render_change()

      assert has_element?(lv, "#setup-recipient-error")
      refute has_element?(lv, "#setup-encryption-next")
    end

    test "a secret key pasted into the check is called out, never echoed", %{conn: conn} do
      {:ok, identity} = Crypt.generate_identity()
      lv = encryption_lv(conn)

      log =
        debug_log(fn ->
          html =
            lv
            |> form("#setup-recipient-check", %{
              "recipient_or_secret" => Crypt.encode_identity(identity)
            })
            |> render_change()

          send(self(), {:html, html})
        end)

      assert_receive {:html, html}
      assert log =~ ~s(HANDLE EVENT "check_recipient")
      refute log =~ @secret
      assert has_element?(lv, "#setup-recipient-error", "That is a secret key")
      refute html =~ Crypt.encode_identity(identity)
      refute has_element?(lv, "#setup-encryption-next")
    end

    test "done in recipient or key mode: the mode, the key ids, and Generate is rotation",
         %{conn: conn} do
      for {mode, text} <- [recipient: "recipient mode", key: "key mode"] do
        lv =
          encryption_lv(build_conn(), %{
            mode: mode,
            key_ids: [
              "sha256:" <> String.duplicate("ab", 32),
              "sha256:" <> String.duplicate("cd", 32)
            ]
          })

        assert state_of(lv, :encryption) == "done"
        assert has_element?(lv, "#setup-encryption-on", text)
        assert has_element?(lv, "#setup-encryption-on [data-role=key-id]", "abababababababab")
        assert has_element?(lv, "#setup-encryption-on [data-role=key-id]", "cdcdcdcdcdcdcdcd")

        assert has_element?(
                 lv,
                 "#setup-encryption-on",
                 "a node without it still writes plaintext"
               )

        assert has_element?(lv, "#setup-encryption-on [data-role=cron-note]", "backup.sh")
        assert has_element?(lv, "#setup-generate-key", "Generate a new key (rotation)")
      end

      _ = conn
    end

    test "what Next says depends on the current mode", %{conn: conn} do
      {:ok, identity} = Crypt.generate_identity()
      recipient = to_string(Crypt.to_recipient(identity))

      for {mode, text} <- [
            off: "point BACKUP_ENCRYPTION_RECIPIENT_FILE at it",
            recipient: "after a compromise, remove it now",
            key: "the old key still gets every new backup"
          ] do
        lv = encryption_lv(build_conn(), %{mode: mode, key_ids: ["sha256:00"]})

        lv
        |> form("#setup-recipient-check", %{"recipient_or_secret" => recipient})
        |> render_change()

        assert has_element?(lv, "#setup-encryption-next[data-mode=#{mode}]", text)

        assert has_element?(lv, "#setup-encryption-next [data-role=one-of-pair]", "never both")
        assert has_element?(lv, "#setup-encryption-next [data-role=cron-note]", "backup.sh")

        if mode == :key,
          do: assert(has_element?(lv, "#setup-encryption-next", "Don't overwrite the old file"))

        if mode == :off,
          do: assert(has_element?(lv, "#setup-encryption-next", "BACKUP_ENCRYPTION_KEY_FILE")),
          else:
            assert(has_element?(lv, "#setup-encryption-next", "--identity-file /path/to/old.key"))
      end

      _ = conn
    end

    test "every other step done with encryption off is protected, and says it is recommended",
         %{conn: conn} do
      stub_status(%{components: verified(), stale?: false})
      stub_encryption(%{})
      put_backups(rclone_remote: ":local:/tmp/kiln-setup-remote")
      lv = mount(conn)

      assert state_of(lv, :encryption) == "recommended"

      assert has_element?(
               lv,
               "#setup-done[data-protected=yes] [data-role=encryption-recommended]"
             )

      assert has_element?(lv, "#setup-progress", "Encrypting them is recommended.")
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
