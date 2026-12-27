defmodule KilnCMSWeb.BackupConsoleOriginLiveTest do
  @moduledoc """
  The Backups and Destinations pages, and the instance security-log CSV,
  while the console shares an origin with more than one organization's sites
  (threat model, residual 16): a site's injected code could otherwise use a
  visiting platform admin's session to add a destination it controls and
  send it every organization's data, or take the instance log.

  Each page shows one note, and every click that could send a backup
  somewhere asks again at the click, so a second organization added after
  the mount is refused too. The pages' refusals are checked here; the
  server-side refusals underneath them in `KilnCMS.Backups.ConsoleOriginTest`.

  `async: false`: it writes `:console_host` and the `KilnCMS.Backups` env,
  both VM-global.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log
  @moduletag :tmp_dir

  import KilnCMS.Test.BackupDestinations, only: [destination!: 2]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.Backups
  alias KilnCMS.Security

  @password "password123456"
  @flash "off while the console shares its address"

  setup %{tmp_dir: tmp} do
    File.mkdir_p!(Path.join([tmp, "backups", "db"]))
    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original,
        enabled: true,
        dir: Path.join(tmp, "backups"),
        media_dir: nil,
        rclone_remote: nil,
        local_destination_roots: []
      )
    )

    console = Application.get_env(:kiln_cms, :console_host)
    Application.delete_env(:kiln_cms, :console_host)

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)

      if console,
        do: Application.put_env(:kiln_cms, :console_host, console),
        else: Application.delete_env(:kiln_cms, :console_host)
    end)

    admin = authed_user(:admin)
    %{admin: admin, row: destination!(%{}, admin)}
  end

  defp authed_user(role) do
    email = "bcol-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp second_org! do
    Ash.Seed.seed!(Accounts.Organization, %{
      name: "Second",
      slug: "bcol-#{System.unique_integer([:positive])}",
      status: :active
    })
  end

  # A console host of its own, and `conn` on it: the bare console host is the
  # default org's console, which an editor path on any other host now
  # redirects to.
  defp console_host!(conn) do
    console = "bcolconsole.#{KilnCMSWeb.Tenant.base_host()}"
    Application.put_env(:kiln_cms, :console_host, console)
    KilnCMS.Cache.Hosts.clear()
    on_exit(fn -> KilnCMS.Cache.Hosts.clear() end)
    %{conn | host: console}
  end

  defp destinations(conn, admin) do
    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/backups/destinations")
    lv
  end

  defp backups(conn, admin) do
    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/backups")
    await_page(lv)
    lv
  end

  defp await_page(lv, tries \\ 20)
  defp await_page(lv, 0), do: flunk("the Backups page was still busy: #{render(lv)}")

  defp await_page(lv, tries) do
    render_async(lv, 2_000)

    unless has_element?(lv, ~s|#backup-page[data-busy="false"]|),
      do: await_page(lv, tries - 1)
  end

  defp stored(row), do: Backups.get_backup_destination!(row.id, actor: Backups.system())

  defp all_destinations, do: Backups.list_backup_destinations!(actor: Backups.system())

  describe "the Destinations page, with two organizations and no console host" do
    test "shows the note from the mount", %{conn: conn, admin: admin} do
      second_org!()
      lv = destinations(conn, admin)
      assert has_element?(lv, "#destinations-origin-refused", "KILN_CONSOLE_HOST")
    end

    test "refuses each click that could send a backup somewhere, writing nothing", %{
      conn: conn,
      admin: admin,
      row: row
    } do
      # Mounted with one organization: the click itself must ask again.
      lv = destinations(conn, admin)
      refute has_element?(lv, "#destinations-origin-refused")
      before = stored(row)
      second_org!()

      clicks = [
        {"new", %{}},
        {"pick", %{"kind" => "fake"}},
        {"edit", %{"id" => row.id}},
        {"toggle", %{"id" => row.id}},
        {"test", %{"id" => row.id}},
        {"test_env", %{}},
        {"adopt", %{"destination" => row.id, "dir" => Ecto.UUID.generate(), "adopt" => "true"}},
        {"scan_host_key", %{"id" => row.id}},
        {"match_host_key", %{"destination_id" => row.id, "fingerprint" => "SHA256:x"}},
        {"trust_host_key", %{"id" => row.id}}
      ]

      for {event, params} <- clicks do
        assert render_click(lv, event, params) =~ @flash, "#{event} was not refused"
      end

      assert has_element?(lv, "#destinations-origin-refused")
      refute has_element?(lv, "#destination-form")
      refute has_element?(lv, "#destination-kind-fake")
      assert stored(row) == before
    end

    test "refuses a Save of a form opened before the second organization", %{
      conn: conn,
      admin: admin
    } do
      lv = destinations(conn, admin)
      lv |> element("#destination-new") |> render_click()
      lv |> element("#destination-kind-fake") |> render_click()
      second_org!()

      html =
        lv
        |> form("#destination-form",
          destination: %{name: "Theirs", settings: %{mode: "ok"}, secrets: %{token: "t"}}
        )
        |> render_submit()

      assert html =~ @flash
      refute Enum.any?(all_destinations(), &(&1.name == "Theirs"))
    end

    test "delete still works", %{conn: conn, admin: admin, row: row} do
      second_org!()
      lv = destinations(conn, admin)

      assert lv |> element("#backup-destination-#{row.id} [data-role=delete]") |> render_click() =~
               "Destination deleted."
    end
  end

  describe "the Destinations page, allowed" do
    test "with a console host of its own, Add opens the picker and there is no note", %{
      conn: conn,
      admin: admin
    } do
      second_org!()
      conn = console_host!(conn)
      lv = destinations(conn, admin)

      refute has_element?(lv, "#destinations-origin-refused")
      lv |> element("#destination-new") |> render_click()
      assert has_element?(lv, "#destination-kind-fake")
    end

    test "with one organization, Add opens the picker", %{conn: conn, admin: admin} do
      lv = destinations(conn, admin)
      lv |> element("#destination-new") |> render_click()
      assert has_element?(lv, "#destination-kind-fake")
    end
  end

  describe "the Backups page, with two organizations and no console host" do
    test "shows one note for downloads and the requests", %{conn: conn, admin: admin} do
      second_org!()
      lv = backups(conn, admin)
      assert has_element?(lv, "#backup-download-refused", "Back up now")
    end

    test "Rescan is hidden, and refused at a click made before", %{conn: conn, admin: admin} do
      lv = backups(conn, admin)
      assert has_element?(lv, "#backup-rescan")
      second_org!()

      assert render_click(lv, "rescan", %{}) =~ @flash
      refute has_element?(backups(conn, admin), "#backup-rescan")

      refute Enum.any?(
               Security.list_instance_events!(actor: admin),
               &(&1.type == :backup_rescanned)
             )
    end

    @tag :pg_tools
    test "Back up now, Resume and Re-send are refused at the click, and nothing starts", %{
      conn: conn,
      admin: admin
    } do
      run =
        %{stamp: "20261118-031700", trigger: "test"}
        |> Backups.start_run!(actor: Backups.system())
        |> Backups.fail_run!(%{error: "boom"}, actor: Backups.system())

      lv = backups(conn, admin)
      refute has_element?(lv, "#backup-download-refused")
      second_org!()

      for {event, params} <- [
            {"backup_now", %{}},
            {"resume_run", %{"id" => run.id}},
            {"resend_run", %{"id" => run.id}}
          ] do
        assert render_click(lv, event, params) =~ @flash, "#{event} was not refused"
      end

      # The click's own check shows the note; the request's alone would not.
      assert has_element?(lv, "#backup-download-refused")
      assert Backups.in_flight() == nil
      assert KilnCMS.Test.BackupChain.step_jobs() == []
    end
  end

  describe "the Backups page's server paths (#3781)" do
    # A failed cron run: its manifest error, and the run imported from it,
    # name the backup directory, as backup.sh's errors do.
    defp failed_cron_run!(dir) do
      error = "pg_dump: could not write #{dir}/db/kiln-db.dump: No space left"

      :ok =
        KilnCMS.Backups.Manifest.write(dir, %KilnCMS.Backups.Manifest{
          started_at: DateTime.utc_now(),
          finished_at: DateTime.utc_now(),
          trigger: "cron",
          ok: false,
          artifacts: [
            %{
              kind: "db",
              path: "#{dir}/db/kiln-db-20261118-031700.dump",
              bytes: 10,
              verified: true
            }
          ],
          error: error
        })

      Backups.import_run!(
        %{
          stamp: "20261118-031700",
          trigger: "cron",
          status: :failed,
          components: [],
          started_at: DateTime.utc_now(),
          finished_at: DateTime.utc_now(),
          error: error,
          artifacts: []
        },
        actor: Backups.system()
      )
    end

    test "with two organizations and no console host, none is shown", %{
      conn: conn,
      admin: admin,
      tmp_dir: tmp
    } do
      dir = Path.join(tmp, "backups")
      run = failed_cron_run!(dir)
      second_org!()

      lv = backups(conn, admin)
      html = render(lv)

      refute html =~ tmp
      assert has_element?(lv, "#backup-dir-hidden")
      assert has_element?(lv, "#backup-run-#{run.id} [data-role=error-hidden]")
      assert html =~ "kiln-db-20261118-031700.dump"
      assert html =~ "isn&#39;t shown while the console shares its address"
    end

    test "with no manifest, the note names the file and not where it is", %{
      conn: conn,
      admin: admin,
      tmp_dir: tmp
    } do
      second_org!()
      html = conn |> backups(admin) |> render()
      refute html =~ tmp
      assert html =~ "Nothing has written manifest.json in the backup directory yet."
    end

    test "with one organization, they are shown", %{conn: conn, admin: admin, tmp_dir: tmp} do
      dir = Path.join(tmp, "backups")
      run = failed_cron_run!(dir)

      lv = backups(conn, admin)
      assert has_element?(lv, "dd", dir)
      assert has_element?(lv, "#backup-run-#{run.id} pre", "could not write #{dir}/db")
      refute has_element?(lv, "#backup-dir-hidden")
      refute has_element?(lv, "[data-role=error-hidden]")
    end
  end

  describe "the Backups page, allowed" do
    @describetag :pg_tools

    test "with a console host of its own, Back up now starts one", %{conn: conn, admin: admin} do
      second_org!()
      conn = console_host!(conn)
      lv = backups(conn, admin)

      refute has_element?(lv, "#backup-download-refused")
      assert render_click(lv, "backup_now", %{}) =~ "Backup started"
    end

    test "with one organization, Back up now starts one", %{conn: conn, admin: admin} do
      lv = backups(conn, admin)
      assert render_click(lv, "backup_now", %{}) =~ "Backup started"
    end
  end

  describe "the instance security-log CSV" do
    setup do
      Security.record_instance_event!(%{type: :backup_canceled, actor_label: "ops@example.com"},
        actor: Security.system()
      )

      :ok
    end

    test "with two organizations and no console host, is refused and the page says so", %{
      conn: conn,
      admin: admin
    } do
      second_org!()

      c = conn |> log_in(admin) |> get(~p"/editor/instance-security-log/export.csv")
      assert json_response(c, 403)["error"] == "console_shares_origin"
      refute c.resp_body =~ "ops@example.com"

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/instance-security-log")
      assert has_element?(lv, "#instance-security-log-refused")
      refute has_element?(lv, "#instance-security-log-export")
    end

    test "with two organizations and no console host, the page itself shows no row", %{
      conn: conn,
      admin: admin
    } do
      second_org!()

      html =
        conn
        |> log_in(admin)
        |> get(~p"/editor/instance-security-log?to=2999-01-01")
        |> html_response(200)

      assert html =~ "instance-security-log-refused"
      refute html =~ "ops@example.com"
    end

    test "a pushed load_more after a second organization drops the rows and reads none", %{
      conn: conn,
      admin: admin
    } do
      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/instance-security-log")
      assert html =~ "ops@example.com"
      second_org!()

      html = render_click(lv, "load_more", %{})
      refute html =~ "ops@example.com"
      assert has_element?(lv, "#instance-security-log-refused")
    end

    test "with a console host of its own, the page shows the rows", %{conn: conn, admin: admin} do
      second_org!()
      conn = console_host!(conn)

      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/instance-security-log")
      assert html =~ "ops@example.com"
      refute has_element?(lv, "#instance-security-log-refused")
    end

    test "a site admin who is no platform admin is still told admin_required", %{conn: conn} do
      second_org!()
      user = authed_user(:editor)

      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: user.id,
        organization_id: Accounts.default_org_id(),
        role: :admin
      })

      c = conn |> log_in(user) |> get(~p"/editor/instance-security-log/export.csv")
      assert json_response(c, 403)["error"] == "admin_required"
    end

    test "with a console host of its own, downloads", %{conn: conn, admin: admin} do
      second_org!()
      conn = console_host!(conn)

      c = conn |> log_in(admin) |> get(~p"/editor/instance-security-log/export.csv")
      assert response(c, 200) =~ "ops@example.com"
    end

    test "with one organization, downloads", %{conn: conn, admin: admin} do
      c = conn |> log_in(admin) |> get(~p"/editor/instance-security-log/export.csv")
      assert response(c, 200) =~ "ops@example.com"
    end

    test "the site log's CSV is not refused", %{conn: conn, admin: admin} do
      second_org!()
      c = conn |> log_in(admin) |> get(~p"/editor/security-log/export.csv")
      assert response(c, 200)
    end
  end
end
