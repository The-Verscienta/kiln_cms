defmodule KilnCMSWeb.BackupDestinationsWebdavLiveTest do
  @moduledoc """
  A WebDAV destination on the Destinations tab (#2222): the form (its
  translated labels, the hint, a write-only password), the row's location,
  its Test against `KilnCMS.Test.FakeWebdav`, and the badge on two folders
  that may be one server's.

  `async: false`: it sets the backup config, application env (VM-global).
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log
  @moduletag :tmp_dir

  import KilnCMS.Test.BackupSchedules, only: [platform_admin: 0]
  import Phoenix.LiveViewTest

  alias KilnCMS.Backups
  alias KilnCMS.Test.FakeWebdav

  @path "/editor/backups/destinations"
  @password "webdav-app-password-123"
  @root "/remote.php/dav/files/alice"

  setup %{tmp_dir: tmp} do
    backups = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(backups,
        enabled: true,
        dir: Path.join(tmp, "backups"),
        rclone_remote: nil,
        local_destination_roots: []
      )
    )

    on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Backups, backups) end)
    :ok
  end

  defp mount(conn) do
    strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)
    admin = platform_admin()

    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => to_string(admin.email), "password" => "password123456"},
        []
      )

    {:ok, lv, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(signed_in)
      |> live(@path)

    lv
  end

  defp stored!(url, username \\ "alice") do
    Backups.create_backup_destination!(
      %{
        name: "Cloud #{System.unique_integer([:positive])}",
        kind: "webdav",
        settings: %{"url" => url, "username" => username},
        secrets: %{"password" => @password}
      },
      actor: platform_admin()
    )
  end

  test "the form takes the folder URL, a username and a password it never shows again", %{
    conn: conn
  } do
    lv = mount(conn)
    lv |> element("#destination-new") |> render_click()
    lv |> element("#destination-kind-webdav") |> render_click()

    assert has_element?(lv, "label[for=destination-new-url]", "Folder URL")
    assert has_element?(lv, "input#destination-new-password[type=password]")
    assert has_element?(lv, "#destination-webdav-hint", "https:// only")
    assert has_element?(lv, "#destination-webdav-hint", "self-signed certificate")

    submit = fn url ->
      lv
      |> form("#destination-form",
        destination: %{
          name: "Cloud",
          settings: %{url: url, username: "alice"},
          secrets: %{password: @password}
        }
      )
      |> render_submit()
    end

    assert submit.("http://cloud.example.com/dav") =~ "the URL must use https://"
    assert Backups.list_backup_destinations!(actor: platform_admin()) == []

    html = submit.("https://cloud.example.com#{@root}/Backups%20Kiln")
    refute html =~ @password

    assert [row] = Backups.list_backup_destinations!(actor: platform_admin())
    assert row.kind == "webdav"
    assert render(lv) =~ "https://alice@cloud.example.com#{@root}/Backups Kiln"
    refute render(lv) =~ @password
  end

  test "Test makes the folder on the server and passes", %{conn: conn} do
    fake = FakeWebdav.start(dav_root: @root, password: @password)
    row = stored!("https://dav.test#{@root}/Backups")
    lv = mount(conn)

    lv |> element("#backup-destination-#{row.id} [data-role=test]") |> render_click()
    html = render_async(lv, 5_000)

    assert html =~ "the test passed",
           inspect(Backups.get_backup_destination!(row.id, actor: platform_admin()))

    assert FakeWebdav.dir?(fake, "#{@root}/Backups/.kiln-test")
  end

  test "a refused login fails the Test, without the password or the server's words", %{
    conn: conn
  } do
    FakeWebdav.start(dav_root: @root, password: "another-password")
    row = stored!("https://dav.test#{@root}/Backups")
    lv = mount(conn)

    lv |> element("#backup-destination-#{row.id} [data-role=test]") |> render_click()
    html = render_async(lv, 5_000)

    assert html =~ "the test failed"
    assert html =~ "refused the username and password"
    refute html =~ @password
    refute html =~ "SERVER-MESSAGE"
  end

  test "two folders that may be one server's say why neither prunes", %{conn: conn} do
    a = stored!("https://cloud.example.com/dav/kiln")
    b = stored!("https://10.0.0.5.nip.io/dav/kiln/inner")
    lv = mount(conn)

    for row <- [a, b] do
      assert has_element?(
               lv,
               "#backup-destination-#{row.id} [data-role=prune-blocked]",
               "on another host, port or account"
             )

      refute has_element?(lv, "#backup-destination-#{row.id} [data-role=prunes]")
    end
  end
end
