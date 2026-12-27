defmodule KilnCMSWeb.BackupLiveDownloadTest do
  @moduledoc """
  The History rows' Download menu (part of #2225): what it offers, and what
  a click does. The click checks the name against the run as the admin,
  writes nothing, and pushes a one-minute link bound to this user, this
  session and this server's backup directory; it never renders a URL.

  `async: false`: it changes the VM-wide `KilnCMS.Backups` env (`:dir`),
  `:console_host`, `:tenant_org_tracking` and the `KilnCMSWeb.Tenant.OrgCount`
  verdict.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.{Token, User}
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, DirId}
  alias KilnCMS.Security
  alias KilnCMSWeb.BackupDownloadToken
  alias KilnCMSWeb.Tenant.OrgCount

  @password "password123456"
  @stamp "20261118-031700"

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_bld_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "db"))
    File.mkdir_p!(Path.join(dir, "media"))

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original, enabled: true, dir: dir, media_dir: nil, keep_days: 14)
    )

    console = Application.get_env(:kiln_cms, :console_host)
    tracking = Application.get_env(:kiln_cms, :tenant_org_tracking)
    verdict = OrgCount.verdict()
    Application.delete_env(:kiln_cms, :console_host)

    on_exit(fn ->
      File.rm_rf!(dir)
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)

      if is_nil(tracking),
        do: Application.delete_env(:kiln_cms, :tenant_org_tracking),
        else: Application.put_env(:kiln_cms, :tenant_org_tracking, tracking)

      OrgCount.put(verdict)

      if console,
        do: Application.put_env(:kiln_cms, :console_host, console),
        else: Application.delete_env(:kiln_cms, :console_host)
    end)

    %{dir: dir}
  end

  defp authed_user(role, attrs \\ %{}) do
    email = "bld-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: email,
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )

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

  defp live_ready(conn) do
    {:ok, lv, _html} = live(conn, ~p"/editor/backups")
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

  defp write!(dir, sub, name) do
    data = :crypto.strong_rand_bytes(2_048)
    File.write!(Path.join([dir, sub, name]), data)
    %{name: name, bytes: byte_size(data)}
  end

  # A succeeded in-app run with a dump and a media set of three parts, the
  # second part pruned here (still on disk) and the third gone.
  defp seeded_run!(dir, opts \\ []) do
    dump = write!(dir, "db", "kiln-db-#{@stamp}.dump")
    [one, two, three] = Artifact.set_names(@stamp, 3)
    one = write!(dir, "media", one)
    two = write!(dir, "media", two)
    three = %{name: three, bytes: 10}

    %{stamp: @stamp, trigger: "test", dir_id: Keyword.get(opts, :dir_id)}
    |> Backups.start_run!(actor: Backups.system())
    |> Backups.finish_run!(
      %{
        artifacts: [
          %{
            kind: :db,
            name: dump.name,
            bytes: dump.bytes,
            verified: true,
            destinations: %{"local" => %{"status" => "ok"}}
          },
          %{
            kind: :media,
            name: "kiln-media-#{@stamp}",
            bytes: one.bytes + two.bytes + three.bytes,
            verified: true,
            destinations: %{"local" => %{"status" => "ok"}},
            parts: [
              %{"name" => one.name, "bytes" => one.bytes},
              %{
                "name" => two.name,
                "bytes" => two.bytes,
                "destinations" => %{"local" => %{"status" => "pruned"}}
              },
              %{"name" => three.name, "bytes" => three.bytes}
            ]
          }
        ]
      },
      actor: Backups.system()
    )
  end

  defp second_org! do
    Ash.Seed.seed!(Accounts.Organization, %{
      name: "Second",
      slug: "bld-second-#{System.unique_integer([:positive])}",
      status: :active
    })
  end

  defp file_button(run, name),
    do: ~s|#download-#{run.id} button[data-role="download-file"][data-file="#{name}"]|

  describe "the menu" do
    test "offers each file that is here and not pruned, and each checksum file", %{
      conn: conn,
      dir: dir
    } do
      run = seeded_run!(dir)
      lv = conn |> log_in(authed_user(:admin)) |> live_ready()

      [one, two, three] = Artifact.set_names(@stamp, 3)

      assert has_element?(lv, file_button(run, "kiln-db-#{@stamp}.dump"))
      assert has_element?(lv, file_button(run, Artifact.sidecar_name(:db, @stamp)))
      assert has_element?(lv, file_button(run, one))
      assert has_element?(lv, file_button(run, Artifact.sidecar_name(:media, @stamp)))

      refute has_element?(lv, file_button(run, two))
      refute has_element?(lv, file_button(run, three))

      assert has_element?(
               lv,
               ~s|#download-#{run.id} [data-kind="media"] [data-role="download-incomplete"]|,
               "Incomplete set"
             )

      refute has_element?(
               lv,
               ~s|#download-#{run.id} [data-kind="db"] [data-role="download-incomplete"]|
             )

      refute render(lv) =~ "/editor/backups/download"
    end

    # #2225: a set a later release recorded with an origin this one doesn't
    # know, written by raw SQL. Its row is listed with
    # its files; nothing is offered for it.
    test "a run of an origin this release doesn't know is listed, with no Download", %{
      conn: conn,
      dir: dir
    } do
      run = seeded_run!(dir)

      KilnCMS.Repo.query!(
        "UPDATE backup_runs SET origin = 'elsewhere' WHERE id = $1::text::uuid",
        [
          run.id
        ]
      )

      lv = conn |> log_in(authed_user(:admin)) |> live_ready()

      assert has_element?(lv, "#backup-run-#{run.id}", "Verified")
      refute has_element?(lv, "#download-#{run.id}")
      refute has_element?(lv, ~s|#backup-run-#{run.id} [phx-click="resume_run"]|)
      refute has_element?(lv, ~s|#backup-run-#{run.id} [phx-click="resend_run"]|)
    end

    # #3838, on this module's page: a rescan's own test needs a destination.
    @tag :tmp_dir
    test "Rescan adds a set found on a destination, shown as imported, with no Download", %{
      conn: conn,
      tmp_dir: site
    } do
      for sub <- ["db", "media"], do: File.mkdir_p!(Path.join(site, sub))
      env = Application.get_env(:kiln_cms, KilnCMS.Backups)
      roots = [local_destination_roots: [site]]
      Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.merge(env, roots))

      admin = authed_user(:admin)

      Backups.create_backup_destination!(
        %{name: "Nas", kind: "local", settings: %{"path" => site}},
        actor: admin
      )

      KilnCMS.Test.BackupDestinations.destination!(
        %{name: "Broken", settings: %{"mode" => "ok", "list_mode" => "fail"}},
        admin
      )

      file = Path.join([site, "db", "kiln-db-20260101-000000.dump"])
      File.write!(file, "PGDMP")
      File.touch!(file, System.os_time(:second) - 30 * 86_400)

      lv = conn |> log_in(admin) |> live_ready()
      lv |> element("#backup-rescan") |> render_click()
      await_page(lv)

      assert has_element?(lv, "[data-role=rescan-summary]", "1 backup was added")
      assert has_element?(lv, "[data-role=rescan-destination][data-state=failed]", "Broken")

      run = Backups.get_run_by_stamp!("20260101-000000", actor: Backups.system())
      row = "#backup-run-#{run.id}"
      assert has_element?(lv, row, "unverified (imported)")
      assert has_element?(lv, "#found-help-#{run.id}")
      refute has_element?(lv, "#download-#{run.id}")
      refute has_element?(lv, "#{row} [data-role=offsite-partial]")
      refute has_element?(lv, ~s|#{row} [phx-click="resume_run"]|)
    end

    test "a run pinned to another server's backup directory says so instead", %{
      conn: conn,
      dir: dir
    } do
      {:ok, _here} = DirId.local(dir)
      run = seeded_run!(dir, dir_id: Ash.UUID.generate())
      lv = conn |> log_in(authed_user(:admin)) |> live_ready()

      assert has_element?(
               lv,
               ~s|#backup-run-#{run.id} [data-role="download-other-server"]|,
               "another server's backup directory"
             )

      refute has_element?(lv, ~s|#backup-run-#{run.id} [data-role="download-dir-id-unreadable"]|)
      refute has_element?(lv, "#download-#{run.id}")
    end

    test "a pinned run on a server whose directory id can't be read says that, not another server",
         %{conn: conn, dir: dir} do
      # No `.kiln-dir-id` here: this server's id can't be read, which says
      # nothing about where the run's files are.
      run = seeded_run!(dir, dir_id: Ash.UUID.generate())
      lv = conn |> log_in(authed_user(:admin)) |> live_ready()

      assert has_element?(
               lv,
               ~s|#backup-run-#{run.id} [data-role="download-dir-id-unreadable"]|,
               "directory id couldn"
             )

      refute has_element?(lv, ~s|#backup-run-#{run.id} [data-role="download-other-server"]|)
      refute has_element?(lv, "#download-#{run.id}")
    end

    test "a run pinned to this server's own directory offers its files", %{conn: conn, dir: dir} do
      {:ok, here} = DirId.local(dir)
      run = seeded_run!(dir, dir_id: here)
      lv = conn |> log_in(authed_user(:admin)) |> live_ready()

      assert has_element?(lv, file_button(run, "kiln-db-#{@stamp}.dump"))

      refute has_element?(
               lv,
               ~s|#backup-run-#{run.id} [data-role^="download-"][data-role$="-unreadable"]|
             )

      refute has_element?(lv, ~s|#backup-run-#{run.id} [data-role="download-other-server"]|)
    end

    test "while the console shares an origin, one note replaces every Download", %{
      conn: conn,
      dir: dir
    } do
      run = seeded_run!(dir)

      Ash.Seed.seed!(Accounts.Organization, %{
        name: "Second",
        slug: "bld-second-#{System.unique_integer([:positive])}",
        status: :active
      })

      lv = conn |> log_in(authed_user(:admin)) |> live_ready()

      assert has_element?(lv, "#backup-download-refused", "KILN_CONSOLE_HOST")
      assert has_element?(lv, "#backup-download-refused", "there is more than one organization")
      refute has_element?(lv, "#download-#{run.id}")
      refute has_element?(lv, ~s|[data-role="download-file"]|)
    end

    # #3473: a node that hasn't counted the organizations yet refuses too,
    # and the note says that rather than claiming a second organization.
    test "while the organizations can't be counted yet, the note says so", %{
      conn: conn,
      dir: dir
    } do
      run = seeded_run!(dir)
      Application.put_env(:kiln_cms, :tenant_org_tracking, true)
      OrgCount.put(:unknown)

      lv = conn |> log_in(authed_user(:admin)) |> live_ready()

      assert has_element?(
               lv,
               "#backup-download-refused",
               "Kiln can't tell yet how many organizations there are"
             )

      refute has_element?(lv, "#backup-download-refused", "there is more than one organization")
      refute has_element?(lv, "#download-#{run.id}")
    end
  end

  # #3473: the refusal is asked again while the page is open, not only at
  # the mount.
  describe "a second organization after the mount" do
    test "an organization's create hides the menus and shows the note, with no reload", %{
      conn: conn,
      dir: dir
    } do
      run = seeded_run!(dir)
      lv = conn |> log_in(authed_user(:admin)) |> live_ready()
      assert has_element?(lv, "#download-#{run.id}")
      refute has_element?(lv, "#backup-download-refused")

      second_org!()
      # What `OrgCount.org_created/0` broadcasts (tracking is off in tests).
      Phoenix.PubSub.broadcast(KilnCMS.PubSub, OrgCount.topic(), {:org_verdict, node(), :multi})

      assert has_element?(lv, "#backup-download-refused", "there is more than one organization")
      refute has_element?(lv, "#download-#{run.id}")
      refute has_element?(lv, ~s|[data-role="download-file"]|)
    end

    test "the page's poll hides them too", %{conn: conn, dir: dir} do
      run = seeded_run!(dir)
      lv = conn |> log_in(authed_user(:admin)) |> live_ready()
      assert has_element?(lv, "#download-#{run.id}")

      second_org!()
      send(lv.pid, :refresh)

      assert has_element?(lv, "#backup-download-refused")
      refute has_element?(lv, "#download-#{run.id}")
    end

    test "a refusal lifted while the page is open brings the menus back at the next poll", %{
      conn: conn,
      dir: dir
    } do
      run = seeded_run!(dir)
      second_org!()
      lv = conn |> log_in(authed_user(:admin)) |> live_ready()
      assert has_element?(lv, "#backup-download-refused")
      refute has_element?(lv, "#download-#{run.id}")

      # As if KILN_CONSOLE_HOST were set, for this test's processes only.
      KilnCMS.ConsoleOriginHelpers.declare_console_host()
      send(lv.pid, :refresh)

      refute has_element?(lv, "#backup-download-refused")
      assert has_element?(lv, "#download-#{run.id}")
    end
  end

  describe "a click" do
    test "pushes a one-minute link for this user, session, run and file, and records nothing",
         %{conn: conn, dir: dir} do
      run = seeded_run!(dir)
      admin = authed_user(:admin)
      lv = conn |> log_in(admin) |> live_ready()
      name = "kiln-db-#{@stamp}.dump"

      lv |> element(file_button(run, name)) |> render_click()

      assert_push_event(lv, "kiln:backup-download", %{
        action: "/editor/backups/download",
        token: token
      })

      assert {:ok, claims} = BackupDownloadToken.verify(token)

      assert claims == %{
               run_id: run.id,
               file: name,
               user_id: admin.id,
               session_jti: Token.peeked_jti(admin.__metadata__.token),
               dir_id: Backups.download_dir_id()
             }

      assert render(lv) =~ "Your download is starting"
      assert Security.list_instance_events!(%{type: :backup_downloaded}, actor: admin) == []
    end

    test "a forged id or name gets an error flash and no link", %{conn: conn, dir: dir} do
      run = seeded_run!(dir)
      lv = conn |> log_in(authed_user(:admin)) |> live_ready()
      [_one, pruned, _three] = Artifact.set_names(@stamp, 3)

      for {id, file, message} <- [
            {Ash.UUID.generate(), "kiln-db-#{@stamp}.dump", "one of this backup"},
            {"not-a-uuid", "kiln-db-#{@stamp}.dump", "one of this backup"},
            {run.id, "../../etc/passwd", "one of this backup"},
            {run.id, pruned, "removed from this server by retention"}
          ] do
        html = render_hook(lv, "download", %{"id" => id, "file" => file})
        assert html =~ message
        refute_push_event(lv, "kiln:backup-download", %{})
      end

      # A mangled payload is a no-op.
      render_hook(lv, "download", %{"id" => run.id})
      refute_push_event(lv, "kiln:backup-download", %{})
    end

    test "a socket that isn't a platform admin's is sent away, with no link", %{dir: dir} do
      run = seeded_run!(dir)

      expired = %{
        role: :editor,
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
      }

      for user <- [%{role: :editor}, %{role: :viewer}, expired, nil] do
        socket = %Phoenix.LiveView.Socket{
          assigns: %{__changed__: %{}, current_user: user, current_session_jti: "jti"}
        }

        assert {:noreply, socket} =
                 KilnCMSWeb.BackupLive.handle_event(
                   "download",
                   %{"id" => run.id, "file" => "kiln-db-#{@stamp}.dump"},
                   socket
                 )

        assert {:live, :redirect, %{to: "/access-denied?needs=platform"}} = socket.redirected
        refute socket.private[:live_temp][:push_events]
      end
    end

    test "a page with no session to bind the link to mints none", %{dir: dir} do
      run = seeded_run!(dir)
      admin = authed_user(:admin)

      socket = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, current_user: admin, current_session_jti: nil, flash: %{}}
      }

      assert {:noreply, socket} =
               KilnCMSWeb.BackupLive.handle_event(
                 "download",
                 %{"id" => run.id, "file" => "kiln-db-#{@stamp}.dump"},
                 socket
               )

      assert socket.assigns.flash["error"] =~ "Sign in again"
      refute socket.private[:live_temp][:push_events]
    end
  end
end
