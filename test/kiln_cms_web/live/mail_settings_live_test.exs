defmodule KilnCMSWeb.MailSettingsLiveTest do
  @moduledoc """
  Coverage for the admin mail-settings page (`/editor/mail`): access control,
  the DKIM key lifecycle through the UI, DNS verification (offline via the
  configured stub resolvers), the port-25 preflight, and test sends.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.Keys
  alias KilnCMS.Mail

  @password "password123456"

  defp authed_user(role) do
    email = "mail-live-#{System.unique_integer([:positive])}@example.com"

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
        %{
          "email" => email,
          "password" => @password
        },
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp mount_as_admin(conn) do
    {:ok, lv, html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor/mail")
    {lv, html}
  end

  describe "authorization" do
    test "anonymous users are redirected to sign-in", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/editor/mail")
    end

    test "editors are redirected away", %{conn: conn} do
      conn = log_in(conn, authed_user(:editor))

      assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
               live(conn, ~p"/editor/mail")
    end

    test "admins can load the page", %{conn: conn} do
      {_lv, html} = mount_as_admin(conn)

      assert html =~ "DKIM key"
      assert html =~ "DNS records"
      assert html =~ "no key — mail goes out unsigned"
      # Local test env: direct delivery off, explained rather than hidden.
      assert html =~ "Direct delivery is off"
    end
  end

  describe "DKIM key lifecycle" do
    test "a key Kiln can't confirm is said until it is rotated", %{conn: conn} do
      {lv, _html} = mount_as_admin(conn)
      refute has_element?(lv, "#mail-dkim-notice")
      lv |> element("button", "Generate key") |> render_click()
      refute has_element?(lv, "#mail-dkim-notice")

      {:ok, pem} = Keys.fetch(:dkim)

      KilnCMS.Repo.update_all("mail_settings",
        set: [sealed_dkim_source: nil, dkim_private_key_encrypted: Keys.Vault.encrypt(pem)]
      )

      {lv, _html} = mount_as_admin(conn)
      assert has_element?(lv, "#mail-dkim-notice", "replaced once")
      lv |> element("button", "Rotate key") |> render_click()
      refute has_element?(lv, "#mail-dkim-notice")

      # No secret opens it.
      KilnCMS.Repo.update_all("mail_settings", set: [sealed_dkim_source: "lost"])
      {lv, _html} = mount_as_admin(conn)
      assert has_element?(lv, "#mail-dkim-notice", "can't be decrypted")
      assert has_element?(lv, "button", "Rotate key")

      # Pointed at a file nobody accepted.
      KilnCMS.Repo.update_all("mail_settings", set: [dkim_key_provider: "file"])
      {lv, _html} = mount_as_admin(conn)
      assert has_element?(lv, "#mail-dkim-notice", "isn't the one that was accepted")
      KilnCMS.Repo.update_all("mail_settings", set: [dkim_key_provider: "database"])

      # A row that names a key and holds none.
      KilnCMS.Repo.update_all("mail_settings", set: [sealed_dkim_source: nil])
      {lv, html} = mount_as_admin(conn)
      assert html =~ "no key — mail goes out unsigned"
      refute has_element?(lv, "button", "Rotate key")
      lv |> element("button", "Generate key") |> render_click()
      assert has_element?(lv, "button", "Rotate key")
    end

    test "generate creates a database key and fills the DNS record", %{conn: conn} do
      {lv, _html} = mount_as_admin(conn)

      html = lv |> element(~s{button[phx-click="generate"]}) |> render_click()

      settings = Mail.get_settings()
      assert settings.dkim_public_key
      assert html =~ settings.dkim_selector
      assert html =~ "v=DKIM1; k=rsa; p=#{settings.dkim_public_key}"
      assert html =~ "Rotate key"
    end

    test "rotate replaces the selector after confirmation", %{conn: conn} do
      {lv, _html} = mount_as_admin(conn)
      lv |> element(~s{button[phx-click="generate"]}) |> render_click()
      before_rotate = Mail.get_settings()

      html = lv |> element(~s{button[phx-click="rotate"]}) |> render_click()

      rotated = Mail.get_settings()
      refute rotated.dkim_selector == before_rotate.dkim_selector
      assert html =~ rotated.dkim_selector
    end

    @tag :tmp_dir
    test "pointing the key at a file checks it and marks the provider active", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      path = Path.join(tmp_dir, "dkim.pem")
      File.write!(path, Keys.generate_rsa_pem())
      {lv, _html} = mount_as_admin(conn)

      lv |> element(~s{input[phx-value-provider="file"]}) |> render_click()

      html =
        lv
        |> form(~s{form[phx-submit="save_key_source"]}, source: %{pointer: path})
        |> render_submit()

      assert html =~ "Key source saved and checked."
      settings = Mail.get_settings()
      assert settings.dkim_key_provider == :file
      assert settings.dkim_public_key
    end

    test "an unusable key source surfaces the provider error", %{conn: conn} do
      {lv, _html} = mount_as_admin(conn)

      lv |> element(~s{input[phx-value-provider="env"]}) |> render_click()

      html =
        lv
        |> form(~s{form[phx-submit="save_key_source"]},
          source: %{pointer: "KILN_TEST_UNSET_#{System.unique_integer([:positive])}"}
        )
        |> render_submit()

      assert html =~ "is not set"
      assert Mail.get_settings().dkim_key_provider == :database
    end
  end

  describe "DNS records and verification" do
    test "saving the server IP validates it", %{conn: conn} do
      {lv, _html} = mount_as_admin(conn)

      lv
      |> form(~s{form[phx-submit="save_server_ip"]}, settings: %{server_ip: "203.0.113.9"})
      |> render_submit()

      assert Mail.get_settings().server_ip == "203.0.113.9"

      html =
        lv
        |> form(~s{form[phx-submit="save_server_ip"]}, settings: %{server_ip: "not-an-ip"})
        |> render_submit()

      assert html =~ "is not a valid IP address"
    end

    test "verify runs the checks (stub DNS: absent records) and persists results", %{conn: conn} do
      {lv, _html} = mount_as_admin(conn)
      lv |> element(~s{button[phx-click="generate"]}) |> render_click()

      lv |> element(~s{button[phx-click="verify"]}) |> render_click()
      html = render_async(lv, 2_000)

      assert html =~ "no SPF record found"
      assert html =~ "no DKIM record found"
      assert html =~ "last checked"

      settings = Mail.get_settings()
      assert %DateTime{} = settings.last_verified_at
      assert settings.verification_results["dmarc"]["status"] == "warn"
    end
  end

  describe "delivery test" do
    test "the port-25 preflight reports the blocked port (stub TCP)", %{conn: conn} do
      {lv, _html} = mount_as_admin(conn)

      lv |> element(~s{button[phx-click="preflight"]}) |> render_click()
      html = render_async(lv, 2_000)

      assert html =~ "blocks outbound SMTP"
      assert html =~ "MAIL_MODE=smtp"
    end

    test "sending a test email reports the delivery outcome", %{conn: conn} do
      {lv, _html} = mount_as_admin(conn)

      lv
      |> form(~s{form[phx-submit="send_test"]}, test: %{to: "probe@example.com"})
      |> render_submit()

      render_async(lv, 2_000)
      # Test adapter accepts everything — the point is the outcome rendering.
      assert lv |> element(~s{[data-test-result="ok"]}) |> has_element?()

      # #1779: a sentence for the admin, not the adapter's receipt term.
      assert has_element?(
               lv,
               ~s{[data-test-result="ok"]},
               "Test email sent to probe@example.com."
             )

      refute render(lv) =~ "%{"
    end

    test "a blank recipient is rejected without crashing the LiveView", %{conn: conn} do
      {lv, _html} = mount_as_admin(conn)

      # A whitespace-only address (the HTML `required` attr is client-side only)
      # would raise in Swoosh.Email.to/2 and crash the process without a guard.
      html =
        lv
        |> form(~s{form[phx-submit="send_test"]}, test: %{to: "   "})
        |> render_submit()

      assert html =~ "Enter an address"
      refute lv |> element(~s{[data-test-result]}) |> has_element?()
    end
  end

  describe "delivery health" do
    test "lists suppressed addresses and removing one clears it", %{conn: conn} do
      admin = authed_user(:admin)
      {:ok, record} = KilnCMS.Mail.suppress_recipient(%{email: "bad@example.com"}, actor: admin)

      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/mail")
      assert html =~ "Suppressed addresses"
      assert html =~ "bad@example.com"

      html =
        lv
        |> element(~s{button[phx-click="unsuppress"][phx-value-id="#{record.id}"]})
        |> render_click()

      assert html =~ "can receive mail again"
      refute html =~ "bad@example.com"
      refute KilnCMS.Mail.suppressed?("bad@example.com")
    end

    test "badges a mail cancelled because its args are no longer read as not sent (#3888)",
         %{conn: conn} do
      KilnCMS.Repo.insert!(%Oban.Job{
        worker: "KilnCMS.Notifications.TaskMailWorker",
        queue: "mail",
        state: "cancelled",
        args: %{"kind" => "assigned", "unsent" => true},
        errors: [%{"error" => "{:cancel, \"queued by a release before 1.11\"}"}],
        attempted_at: DateTime.utc_now()
      })

      {:ok, _lv, html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor/mail")
      assert html =~ "not sent"
      assert html =~ "queued by a release before 1.11"
      refute html =~ "hard bounce"
    end
  end
end
