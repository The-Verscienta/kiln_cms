defmodule KilnCMSWeb.BackupSettingsLiveTest do
  @moduledoc """
  The Settings tab (`/editor/backups/settings`, part of #2231): the backup
  settings this node runs with, read-only, each with its source; for platform
  admins only; never the rclone remote's value, the database URL or a
  refused value's raw text; and no paths while the console shares an origin.

  `async: false`: it sets the `KilnCMS.Backups` and `KilnCMS.Backups.Before`
  config, both VM-global.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.ConsoleOriginHelpers
  alias KilnCMSWeb.BackupSettingsLive

  @password "password123456"

  setup do
    backups = Application.get_env(:kiln_cms, KilnCMS.Backups)
    before = Application.get_env(:kiln_cms, KilnCMS.Backups.Before)
    crypt = Application.get_env(:kiln_cms, KilnCMS.Backups.Crypt)

    on_exit(fn ->
      if crypt,
        do: Application.put_env(:kiln_cms, KilnCMS.Backups.Crypt, crypt),
        else: Application.delete_env(:kiln_cms, KilnCMS.Backups.Crypt)

      Application.put_env(:kiln_cms, KilnCMS.Backups, backups)

      if before,
        do: Application.put_env(:kiln_cms, KilnCMS.Backups.Before, before),
        else: Application.delete_env(:kiln_cms, KilnCMS.Backups.Before)
    end)

    :ok
  end

  defp put_backups(opts),
    do:
      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups,
        Keyword.merge(Application.get_env(:kiln_cms, KilnCMS.Backups, []), opts)
      )

  defp put_before(opts),
    do:
      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups.Before,
        Keyword.merge(Application.get_env(:kiln_cms, KilnCMS.Backups.Before, []), opts)
      )

  # Configures backup encryption as the boot would from these variables. Key
  # parsing needs no ML-KEM, so the capabilities can say it is there.
  defp put_crypt(env) do
    caps = %KilnCMS.Crypto.Capabilities{
      openssl: "test",
      kems: [:mlkem768],
      signatures: [],
      tls_groups: [],
      ssh_kex: []
    }

    {:ok, opts} = KilnCMS.Backups.Crypt.Config.read(&Map.get(env, &1), caps)
    Application.put_env(:kiln_cms, KilnCMS.Backups.Crypt, opts)
  end

  defp authed_user(role, attrs \\ %{}) do
    email = "bsl-#{System.unique_integer([:positive])}@example.com"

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

    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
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

  defp admin_conn(conn, attrs \\ %{}), do: log_in(conn, authed_user(:admin, attrs))

  defp second_org! do
    Ash.Seed.seed!(Accounts.Organization, %{
      name: "Second",
      slug: "bsl-#{System.unique_integer([:positive])}",
      status: :active
    })
  end

  defp source_of(lv, var), do: lv |> element("#backup-setting-#{var}") |> render()

  describe "who" do
    @tag :console_host_declared
    test "a platform admin gets the page, with the Settings tab current, before Log", %{
      conn: conn
    } do
      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      assert has_element?(lv, "h1", "Backup settings")
      assert has_element?(lv, "#backup-tab-settings[aria-current=page]", "Settings")

      assert KilnCMSWeb.BackupComponents.tab_keys() ==
               [:history, :schedule, :destinations, :settings, :log]
    end

    test "an editor, an org admin and an expired grant are sent away at mount", %{conn: conn} do
      org_admin = authed_user(:editor)

      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: org_admin.id,
        organization_id: Accounts.default_org_id(),
        role: :admin
      })

      expired = authed_user(:editor)

      {1, _} =
        KilnCMS.Repo.update_all(
          from(u in "users", where: u.id == type(^expired.id, :binary_id)),
          set: [
            granted_role: "admin",
            granted_role_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
          ]
        )

      assert {:error, {:live_redirect, %{to: "/access-denied?needs=platform"}}} =
               build_conn() |> log_in(org_admin) |> live(~p"/editor/backups/settings")

      for user <- [authed_user(:editor), expired] do
        assert {:error, {_redirect, %{to: "/access-denied" <> _}}} =
                 build_conn() |> log_in(user) |> live(~p"/editor/backups/settings")
      end

      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/editor/backups/settings")
    end

    test "mount and handle_params refuse a demoted admin on their own, reading nothing" do
      expired = %{
        role: :editor,
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
      }

      for user <- [%{role: :editor}, expired] do
        socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, current_user: user}}

        assert {:noreply, refused} = BackupSettingsLive.handle_params(%{}, "/", socket)
        assert {:live, :redirect, %{to: "/access-denied?needs=platform"}} = refused.redirected
        refute Map.has_key?(refused.assigns, :rows)

        assert {:ok, mounted} = BackupSettingsLive.mount(%{}, %{}, socket)
        assert {:live, :redirect, %{to: "/access-denied?needs=platform"}} = mounted.redirected
        refute Map.has_key?(mounted.assigns, :rows)
      end
    end
  end

  describe "the rows" do
    @describetag :console_host_declared

    test "every setting is shown with its value, and dev/test read every source as default",
         %{conn: conn} do
      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      for var <- ~w(BACKUP_ENABLED BACKUP_DIR BACKUP_KEEP_DAYS BACKUP_STALE_AFTER_HOURS
                    BACKUP_MEDIA_PART_MB BACKUP_MEDIA_EXCLUDE BACKUP_LOCK_WAIT_SECONDS
                    BACKUP_FREE_SPACE_CHECK BACKUP_RCLONE_REMOTE BACKUP_RCLONE_REMOTE_PRUNE
                    BACKUP_BEFORE_MIGRATE BACKUP_BEFORE_MIGRATE_REUSE_MINUTES
                    BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES BACKUP_BEFORE_EMPTY_TRASH
                    BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES BACKUP_BEFORE_DELETE_FORM
                    BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES BACKUP_BEFORE_ALLOW_FAILURE
                    BACKUP_ENCRYPTION_KEY BACKUP_ENCRYPTION_RECIPIENT) do
        assert has_element?(lv, "#backup-setting-#{var}[data-source=default]", var)
      end

      refute has_element?(lv, "#backup-setting-BACKUP_DATABASE_URL")
      assert has_element?(lv, "#backup-setting-BACKUP_KEEP_DAYS [data-role=value]", "14 days")
      assert has_element?(lv, "#backup-setting-BACKUP_DIR [data-role=value]", "/var/backups/kiln")
    end

    test "each source label: environment, default, and refused without the raw value", %{
      conn: conn
    } do
      put_backups(
        keep_days: 7,
        sources: %{"BACKUP_KEEP_DAYS" => :env, "BACKUP_STALE_AFTER_HOURS" => :refused}
      )

      put_before(sources: %{"BACKUP_BEFORE_ALLOW_FAILURE" => :refused})

      # The boot warnings carry the raw text; the page never reads them.
      Application.put_env(:kiln_cms, :config_warnings, [
        {"BACKUP_STALE_AFTER_HOURS", "raw-refused-text", :positive_integer}
      ])

      {:ok, lv, html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      assert has_element?(lv, "#backup-setting-BACKUP_KEEP_DAYS[data-source=env]")
      assert source_of(lv, "BACKUP_KEEP_DAYS") =~ "Environment"
      assert source_of(lv, "BACKUP_KEEP_DAYS") =~ "7 days"

      assert has_element?(lv, "#backup-setting-BACKUP_STALE_AFTER_HOURS[data-source=refused]")
      assert source_of(lv, "BACKUP_STALE_AFTER_HOURS") =~ "Your value was refused, default used"
      assert source_of(lv, "BACKUP_STALE_AFTER_HOURS") =~ "36 hours"

      assert has_element?(lv, "#backup-setting-BACKUP_BEFORE_ALLOW_FAILURE[data-source=refused]")
      assert source_of(lv, "BACKUP_LOCK_WAIT_SECONDS") =~ "Not set in the environment"

      refute html =~ "raw-refused-text"
      refute render(lv) =~ "raw-refused-text"
    after
      Application.delete_env(:kiln_cms, :config_warnings)
    end

    test "a source this release doesn't know reads as the default", %{conn: conn} do
      put_backups(sources: %{"BACKUP_ENABLED" => :something_newer})
      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      assert has_element?(lv, "#backup-setting-BACKUP_ENABLED[data-source=default]")
    end

    test "never renders the rclone remote or the database URL, only whether a remote is set",
         %{conn: conn} do
      put_backups(
        rclone_remote: ":s3,access_key_id=AKIAEXAMPLE,secret_access_key=s3cr3t-remote:bucket",
        database_url: "postgres://kiln:s3cr3t-db@db.internal/kiln",
        sources: %{"BACKUP_RCLONE_REMOTE" => :env}
      )

      conn = admin_conn(conn)
      dead = conn |> get(~p"/editor/backups/settings") |> html_response(200)
      {:ok, lv, html} = live(conn, ~p"/editor/backups/settings")

      for page <- [dead, html, render(lv)],
          secret <- ~w(s3cr3t-remote s3cr3t-db AKIAEXAMPLE db.internal secret_access_key) do
        refute page =~ secret
      end

      assert has_element?(lv, "#backup-setting-BACKUP_RCLONE_REMOTE [data-role=value]", "Set")

      assert has_element?(
               lv,
               "#backup-setting-BACKUP_RCLONE_REMOTE a[href='/editor/backups/destinations']"
             )
    end

    test "an unset remote says so", %{conn: conn} do
      put_backups(rclone_remote: nil)
      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      assert has_element?(lv, "#backup-setting-BACKUP_RCLONE_REMOTE [data-role=value]", "Not set")
    end

    test "encryption rows: Set with the short key ids and a not-applied note, never a key",
         %{conn: conn} do
      new_key = fn ->
        "age-secret-key-pq-"
        |> KilnCMS.Backups.Crypt.Bech32.encode(:crypto.strong_rand_bytes(32))
        |> String.upcase()
      end

      key = new_key.()
      {:ok, offline} = KilnCMS.Backups.Crypt.parse_identity(new_key.())
      offline = offline |> KilnCMS.Backups.Crypt.to_recipient() |> to_string()
      put_crypt(%{"BACKUP_ENCRYPTION_KEY" => key, "BACKUP_ENCRYPTION_RECIPIENT" => offline})

      conn = admin_conn(conn)
      dead = conn |> get(~p"/editor/backups/settings") |> html_response(200)
      {:ok, lv, html} = live(conn, ~p"/editor/backups/settings")

      for page <- [dead, html, render(lv)], secret <- [key, String.downcase(key), offline] do
        refute page =~ secret
      end

      key_id = KilnCMS.Backups.Crypt.Config.key_id()

      assert has_element?(
               lv,
               "#backup-setting-BACKUP_ENCRYPTION_KEY[data-source=env] [data-role=key-id]",
               KilnCMS.Backups.Crypt.short_key_id(key_id)
             )

      assert has_element?(lv, "#backup-setting-BACKUP_ENCRYPTION_KEY [data-role=value]", "Set")
      assert has_element?(lv, "#backup-encryption-key-not-applied", "Not applied to backups yet")

      assert has_element?(
               lv,
               "#backup-setting-BACKUP_ENCRYPTION_RECIPIENT[data-source=env] [data-role=key-id]"
             )

      assert has_element?(lv, "#backup-encryption-recipient-not-applied")
    end

    test "unset encryption rows say Not set, with no note", %{conn: conn} do
      Application.delete_env(:kiln_cms, KilnCMS.Backups.Crypt)
      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      for var <- ~w(BACKUP_ENCRYPTION_KEY BACKUP_ENCRYPTION_RECIPIENT) do
        assert has_element?(
                 lv,
                 "#backup-setting-#{var}[data-source=default] [data-role=value]",
                 "Not set"
               )
      end

      refute has_element?(lv, "#backup-encryption-key-not-applied")
      refute has_element?(lv, "#backup-encryption-recipient-not-applied")
    end

    test "the exclusion globs and the BACKUP_BEFORE_* values are shown", %{conn: conn} do
      put_backups(media_exclude: ["tmp/**", "cache/*.bin"])
      put_before(migrate: false, migrate_reuse_minutes: 0, allow_failure: [:migrate])
      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      assert source_of(lv, "BACKUP_MEDIA_EXCLUDE") =~ "tmp/**, cache/*.bin"
      assert source_of(lv, "BACKUP_BEFORE_MIGRATE") =~ "Off"
      assert source_of(lv, "BACKUP_BEFORE_MIGRATE_REUSE_MINUTES") =~ "0 minutes"
      assert source_of(lv, "BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES") =~ "60 minutes"
      assert source_of(lv, "BACKUP_BEFORE_ALLOW_FAILURE") =~ "migrate"
    end

    # #3780: with in-app backups off, the boot skips the backup before
    # migrations whatever BACKUP_BEFORE_MIGRATE says, so "On" alone would
    # read as a promise the server won't keep.
    test "back up before migrations: On keeps its value, with a note while in-app backups are off",
         %{conn: conn} do
      put_before(migrate: true)
      put_backups(enabled: false)
      assert KilnCMS.Backups.Before.skip_reason(:migrate) == :disabled

      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      assert has_element?(lv, "#backup-setting-BACKUP_BEFORE_MIGRATE [data-role=value]", "On")

      assert has_element?(
               lv,
               "#backup-setting-BACKUP_BEFORE_MIGRATE #backup-before-migrate-skipped",
               "Off while in-app backups are off"
             )
    end

    test "back up before migrations: no note while in-app backups are on, or when it is Off",
         %{conn: conn} do
      put_before(migrate: true)
      put_backups(enabled: true)
      assert KilnCMS.Backups.Before.skip_reason(:migrate) == nil

      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      assert has_element?(lv, "#backup-setting-BACKUP_BEFORE_MIGRATE [data-role=value]", "On")
      refute has_element?(lv, "#backup-before-migrate-skipped")

      # Off already says it: no note on top.
      put_before(migrate: false)
      put_backups(enabled: false)
      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      assert has_element?(lv, "#backup-setting-BACKUP_BEFORE_MIGRATE [data-role=value]", "Off")
      refute has_element?(lv, "#backup-before-migrate-skipped")
    end

    test "the editor operations' backups: value, source and a refused value", %{conn: conn} do
      put_before(
        empty_trash: false,
        empty_trash_reuse_minutes: 0,
        delete_form: true,
        delete_form_reuse_minutes: 30,
        sources: %{
          "BACKUP_BEFORE_EMPTY_TRASH" => :env,
          "BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES" => :env,
          "BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES" => :refused
        }
      )

      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      assert has_element?(lv, "#backup-setting-BACKUP_BEFORE_EMPTY_TRASH[data-source=env]")
      assert source_of(lv, "BACKUP_BEFORE_EMPTY_TRASH") =~ "Back up before Empty trash"
      assert source_of(lv, "BACKUP_BEFORE_EMPTY_TRASH") =~ "Off"
      assert source_of(lv, "BACKUP_BEFORE_EMPTY_TRASH") =~ "Environment"
      assert source_of(lv, "BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES") =~ "0 minutes"

      assert has_element?(lv, "#backup-setting-BACKUP_BEFORE_DELETE_FORM[data-source=default]")
      assert source_of(lv, "BACKUP_BEFORE_DELETE_FORM") =~ "On"
      assert source_of(lv, "BACKUP_BEFORE_DELETE_FORM") =~ "Not set in the environment"

      assert has_element?(
               lv,
               "#backup-setting-BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES[data-source=refused]"
             )

      assert source_of(lv, "BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES") =~ "30 minutes"

      assert source_of(lv, "BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES") =~
               "Your value was refused, default used"
    end

    # #3780, widened: the editor operations' backups are skipped too while
    # in-app backups are off.
    test "the editor operations' backups: On gets the note while in-app backups are off",
         %{conn: conn} do
      put_before(empty_trash: true, delete_form: true)
      put_backups(enabled: false)

      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      assert has_element?(
               lv,
               "#backup-setting-BACKUP_BEFORE_EMPTY_TRASH #backup-before-empty-trash-skipped",
               "Off while in-app backups are off"
             )

      assert has_element?(
               lv,
               "#backup-setting-BACKUP_BEFORE_DELETE_FORM #backup-before-delete-form-skipped",
               "Off while in-app backups are off"
             )

      # Off already says it, and nothing is skipped while backups are on.
      put_before(empty_trash: false)
      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")
      refute has_element?(lv, "#backup-before-empty-trash-skipped")
      assert has_element?(lv, "#backup-before-delete-form-skipped")

      put_backups(enabled: true)
      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")
      refute has_element?(lv, "#backup-before-delete-form-skipped")
    end
  end

  describe "while the console shares an origin" do
    test "the notice shows, and the backup directory and exclusion globs are hidden", %{
      conn: conn
    } do
      put_backups(dir: "/srv/secret-backup-dir", media_exclude: ["private-glob/**"])
      second_org!()

      conn = admin_conn(conn)
      dead = conn |> get(~p"/editor/backups/settings") |> html_response(200)
      {:ok, lv, html} = live(conn, ~p"/editor/backups/settings")

      assert has_element?(lv, "#console-origin-notice")

      for page <- [dead, html, render(lv)] do
        refute page =~ "/srv/secret-backup-dir"
        refute page =~ "private-glob"
      end

      assert has_element?(lv, "#backup-setting-BACKUP_DIR [data-role=value]", "Hidden")
      assert has_element?(lv, "#backup-setting-BACKUP_MEDIA_EXCLUDE [data-role=value]", "Hidden")
      # The other rows still show.
      assert has_element?(lv, "#backup-setting-BACKUP_KEEP_DAYS [data-role=value]", "14 days")
    end

    test "with a console host the paths show and there is no notice", %{conn: conn} do
      put_backups(dir: "/srv/visible-backup-dir")
      second_org!()
      ConsoleOriginHelpers.declare_console_host()

      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")

      refute has_element?(lv, "#console-origin-notice")
      assert has_element?(lv, "#backup-setting-BACKUP_DIR", "/srv/visible-backup-dir")
    end

    test "a verdict that flips mid-session hides the paths at the next patch", %{conn: conn} do
      put_backups(dir: "/srv/flip-backup-dir")
      ConsoleOriginHelpers.declare_console_host()
      {:ok, lv, _html} = conn |> admin_conn() |> live(~p"/editor/backups/settings")
      assert has_element?(lv, "#backup-setting-BACKUP_DIR", "/srv/flip-backup-dir")

      ConsoleOriginHelpers.forget_console_host()
      second_org!()
      render_patch(lv, ~p"/editor/backups/settings")

      assert has_element?(lv, "#console-origin-notice")
      refute render(lv) =~ "/srv/flip-backup-dir"
    end
  end

  describe "backup emails" do
    @describetag :console_host_declared

    test "the admin's own choice, linking to the anchor in their settings", %{conn: conn} do
      conn = admin_conn(conn, %{notify_on_backup: :every_run})
      {:ok, lv, _html} = live(conn, ~p"/editor/backups/settings")

      assert has_element?(lv, "#backup-settings-report", "Every run")

      assert has_element?(
               lv,
               "#backup-settings-report-link[href='/editor/settings#notify-on-backup']"
             )

      # The anchor is really there for this admin.
      {:ok, settings, _html} = live(conn, ~p"/editor/settings")
      assert has_element?(settings, "#notify-on-backup")
    end

    test "plain text, no link, when the settings page wouldn't render the anchor" do
      # `KilnCMSWeb.SettingsLive` draws the anchor on its own predicate
      # (`Scoping.platform_admin?/1`, which also excludes an anonymized
      # account, unlike the route's gate); when it says no, this page links
      # nowhere.
      user = %{authed_user(:admin) | anonymized_at: DateTime.utc_now()}
      refute KilnCMS.Accounts.Scoping.platform_admin?(user)

      socket = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, current_user: user, current_org: nil, flash: %{}}
      }

      assert {:ok, mounted} = BackupSettingsLive.mount(%{}, %{}, socket)
      assert mounted.assigns.backup_reports? == false

      html =
        render_component(&BackupSettingsLive.backup_emails/1,
          user: user,
          link?: mounted.assigns.backup_reports?
        )

      assert html =~ "Failures only"
      refute html =~ "backup-settings-report-link"
      refute html =~ "#notify-on-backup"
    end
  end
end
