defmodule KilnCMSWeb.SettingsLiveTest do
  @moduledoc false
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User

  @password "password123456"

  defp authed_user(role, attrs \\ %{}) do
    email = "settings-live-#{System.unique_integer([:positive])}@example.com"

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
        %{
          "email" => email,
          "password" => @password
        },
        []
      )

    user
  end

  # On the main host, where the page manages second factors.
  defp log_in(conn, user) do
    conn
    |> main_host_conn()
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp reload(user), do: Ash.get!(User, user.id, authorize?: false)

  defp in_hours(hours), do: DateTime.add(DateTime.utc_now(), hours, :hour)

  defp access_tier(view) do
    view
    |> element("#settings-access-role-tier")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.trim()
  end

  defp seed_membership(user, attrs) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.OrgMembership,
      Map.merge(%{user_id: user.id, organization_id: KilnCMS.Accounts.default_org_id()}, attrs)
    )
  end

  describe "authorization" do
    test "anonymous users are redirected to sign-in", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/editor/settings")
    end

    test "editors can load their settings", %{conn: conn} do
      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor/settings")
      assert html =~ "Email notifications"
      assert html =~ "Review requested"
    end

    test "says task mail has no preference (#3039)", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor/settings")

      assert lv
             |> element("#settings-email-notifications #settings-task-mail-note")
             |> render() =~ "Task assignments and the daily task digest are always sent."
    end

    test "offers a self-service data export link (#212)", %{conn: conn} do
      {:ok, _lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor/settings")
      assert html =~ "Export my data"
      assert html =~ ~p"/editor/account/export.json"
    end
  end

  # Usability pass, M5: the nav calls this screen "Your settings" and site
  # configuration lives in the Configure hub, so a page titled plain "Settings"
  # sent people looking for site settings to the wrong place.
  describe "naming" do
    test "the page is titled Your settings, like the nav", %{conn: conn} do
      {:ok, lv, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor/settings")

      assert has_element?(lv, "h1", "Your settings")
      assert html =~ ~r/<title[^>]*>\s*Your settings/
    end
  end

  describe "the sidebar preset" do
    test "offers both presets and marks the current one", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor/settings")

      assert has_element?(lv, ~s(#settings-nav-preset-essentials[aria-pressed="true"]))
      assert has_element?(lv, ~s(#settings-nav-preset-everything[aria-pressed="false"]))
    end

    test "choosing Everything saves it and redraws the sidebar", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/settings")

      refute has_element?(lv, ~s(aside a.side-link[href="/editor/taxonomy"]))

      lv |> element("#settings-nav-preset-everything") |> render_click()

      assert reload(user).nav_preset == :everything
      assert has_element?(lv, ~s(#settings-nav-preset-everything[aria-pressed="true"]))
      assert has_element?(lv, ~s(aside a.side-link[href="/editor/taxonomy"]))
      assert has_element?(lv, "aside #nav-preset-switch", "Show essentials")
    end
  end

  describe "the content list's status marks" do
    test "words are the default", %{conn: conn} do
      user = authed_user(:editor)
      assert user.status_marks == :words

      {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/settings")

      assert has_element?(lv, ~s(#settings-status-marks-words[aria-pressed="true"]))
      assert has_element?(lv, ~s(#settings-status-marks-trigrams[aria-pressed="false"]))
    end

    test "opting into trigram glyphs saves it, and words switch it back", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/settings")

      lv |> element("#settings-status-marks-trigrams") |> render_click()

      assert reload(user).status_marks == :trigrams
      assert has_element?(lv, ~s(#settings-status-marks-trigrams[aria-pressed="true"]))

      lv |> element("#settings-status-marks-words") |> render_click()

      assert reload(user).status_marks == :words
      assert has_element?(lv, ~s(#settings-status-marks-words[aria-pressed="true"]))
    end

    test "an unknown value is ignored", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/settings")

      render_click(lv, "set_status_marks", %{"marks" => "bagua"})

      assert reload(user).status_marks == :words
    end

    test "one account cannot set another's", %{conn: _conn} do
      user = authed_user(:editor)
      other = authed_user(:editor)

      assert {:error, %Ash.Error.Forbidden{}} =
               KilnCMS.Accounts.set_status_marks(user, :trigrams, actor: other)
    end
  end

  describe "saving preferences" do
    test "muting an event persists to the user", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/settings")

      lv
      |> form("#notification-prefs-form",
        user: %{
          "notify_on_review_request" => "true",
          "notify_on_publish" => "false",
          "notify_on_return_to_draft" => "true"
        }
      )
      |> render_submit()

      reloaded = reload(user)
      assert reloaded.notify_on_review_request == true
      assert reloaded.notify_on_publish == false
      assert reloaded.notify_on_return_to_draft == true
    end
  end

  # #141: profile (display name) and password change have web UIs.
  describe "profile" do
    test "updates the display name", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, lv, html} = conn |> log_in(user) |> live(~p"/editor/settings")
      assert html =~ "Display name"

      lv
      |> form("#profile-form", user: %{"name" => "Ada Lovelace"})
      |> render_submit()

      assert reload(user).name == "Ada Lovelace"
    end
  end

  describe "password" do
    test "changes the password with the correct current password", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, lv, html} = conn |> log_in(user) |> live(~p"/editor/settings")
      assert html =~ "Change password"

      lv
      |> form("#password-form",
        user: %{
          "current_password" => @password,
          "password" => "newpassword789",
          "password_confirmation" => "newpassword789"
        }
      )
      |> render_submit()

      # The change revokes this session too (#734), so the page sends the user
      # to sign in again — `KilnCMSWeb.PasswordRotationTest` covers why.
      flash = assert_redirect(lv, ~p"/sign-in")
      assert flash["info"] =~ "Password changed"

      # The new password now authenticates.
      strategy = AshAuthentication.Info.strategy!(User, :password)

      assert {:ok, _} =
               AshAuthentication.Strategy.action(
                 strategy,
                 :sign_in,
                 %{
                   "email" => to_string(reload(user).email),
                   "password" => "newpassword789"
                 },
                 []
               )
    end

    # #1652. `log_out_everywhere` revokes the stored tokens, but a mounted
    # LiveView authorized once, at connect, and kept working until reconnect.
    # A socket is dropped by a "disconnect" broadcast on its session's
    # `live_socket_id` (Phoenix closes the transport on it), so this asserts on
    # the id sign-in writes into THIS session (`put_live_socket_id/2`, as
    # `complete_sign_in/3` does), not on a topic name recomputed from the user.
    test "changing the password drops the session's live sockets", %{conn: conn} do
      user = authed_user(:editor)
      conn = conn |> log_in(user) |> KilnCMSWeb.AuthController.put_live_socket_id(user)
      socket_id = get_session(conn, :live_socket_id)
      assert is_binary(socket_id)

      {:ok, lv, _html} = live(conn, ~p"/editor/settings")
      KilnCMSWeb.Endpoint.subscribe(socket_id)

      lv
      |> form("#password-form",
        user: %{
          "current_password" => @password,
          "password" => "newpassword789",
          "password_confirmation" => "newpassword789"
        }
      )
      |> render_submit()

      assert_receive %Phoenix.Socket.Broadcast{topic: ^socket_id, event: "disconnect"}, 2_000
    end

    test "a refused password change drops nothing", %{conn: conn} do
      user = authed_user(:editor)
      conn = conn |> log_in(user) |> KilnCMSWeb.AuthController.put_live_socket_id(user)
      socket_id = get_session(conn, :live_socket_id)

      {:ok, lv, _html} = live(conn, ~p"/editor/settings")
      KilnCMSWeb.Endpoint.subscribe(socket_id)

      lv
      |> form("#password-form",
        user: %{
          "current_password" => "wrongpassword",
          "password" => "newpassword789",
          "password_confirmation" => "newpassword789"
        }
      )
      |> render_submit()

      refute_receive %Phoenix.Socket.Broadcast{topic: ^socket_id, event: "disconnect"}, 200
    end

    test "rejects a wrong current password", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/settings")

      result =
        lv
        |> form("#password-form",
          user: %{
            "current_password" => "wrongpassword",
            "password" => "newpassword789",
            "password_confirmation" => "newpassword789"
          }
        )
        |> render_submit()

      assert result =~ "Couldn&#39;t change your password"
    end
  end

  describe "two-factor enrolment (#331)" do
    alias KilnCMS.Accounts
    alias KilnCMS.Accounts.RecoveryCodes
    alias KilnCMS.TwoFactorFixtures

    # `current_code/1` takes the user and prefers the PENDING secret, which is
    # what a mid-enrolment test needs — asking for `totp_secret` there produces a
    # code for the factor being replaced.
    defp current_code(user), do: TwoFactorFixtures.current_code(reload(user))

    test "enrolment shows a QR code; confirming mints show-once recovery codes", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, lv, _html} = live(log_in(conn, user), ~p"/editor/settings")

      lv |> element("button", "Enable two-factor authentication") |> render_click()
      html = render(lv)
      assert html =~ "totp-qr"
      assert html =~ "<svg"

      lv |> form("#confirm-totp-form", %{"code" => current_code(user)}) |> render_submit()

      # The freshly minted codes are on screen (show-once) and only hashes stored.
      html = render(lv)
      assert html =~ "recovery-codes"
      assert length(Regex.scan(~r/[A-Z2-7]{4}-[A-Z2-7]{4}/, html)) >= RecoveryCodes.count()
      assert length(reload(user).totp_recovery_hashes) == RecoveryCodes.count()

      lv |> element("button", "saved them") |> render_click()
      refute render(lv) =~ "recovery-codes"
    end

    # `User.:confirm_totp` mails the owner on a first setup and a replacement
    # alike (#2828). The line sits beside what adds one (#2886): the Enable
    # button and the setup form, not the app once it is on.
    test "says that adding or replacing the authenticator app sends a mail", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, lv, _html} = live(log_in(conn, user), ~p"/editor/settings")

      line = "We'll email you when an authenticator app is added or replaced."
      assert has_element?(lv, "#settings-two-factor #totp-added-mail", line)

      lv |> element("button", "Enable two-factor authentication") |> render_click()
      assert has_element?(lv, "#settings-two-factor #totp-added-mail", line)

      lv |> form("#confirm-totp-form", %{"code" => current_code(user)}) |> render_submit()
      assert has_element?(lv, "#settings-two-factor", "Two-factor authentication is on.")
      refute has_element?(lv, "#totp-added-mail")
    end

    test "regenerating replaces the set; disabling clears it", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, user} = Accounts.setup_totp(user, %{}, actor: user)
      code = TwoFactorFixtures.current_code(user.totp_pending_secret)
      {:ok, user} = Accounts.confirm_totp(user, %{code: code}, actor: user)
      original = reload(user).totp_recovery_hashes

      {:ok, lv, _html} = live(log_in(conn, user), ~p"/editor/settings")

      lv |> form("#regenerate-recovery-form", %{"code" => current_code(user)}) |> render_submit()
      regenerated = reload(user).totp_recovery_hashes
      assert length(regenerated) == RecoveryCodes.count()
      assert MapSet.disjoint?(MapSet.new(original), MapSet.new(regenerated))

      lv |> form("#disable-totp-form", %{"code" => current_code(user)}) |> render_submit()
      assert reload(user).totp_recovery_hashes == []
      assert is_nil(reload(user).totp_secret)
    end

    # #1675. Someone who signed in with a recovery code has usually lost the
    # authenticator, so the disable/regenerate forms (both ask for a live code)
    # are a dead end. The backend already waives the outgoing factor for a
    # recovery-code session (#786); this is the UI that reaches it.
    test "after a recovery-code sign-in, a new authenticator can be enrolled", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, user} = Accounts.setup_totp(user, %{}, actor: user)
      code = TwoFactorFixtures.current_code(user.totp_pending_secret)
      {:ok, user} = Accounts.confirm_totp(user, %{code: code}, actor: user)
      old_secret = reload(user).totp_secret

      conn =
        conn
        |> main_host_conn()
        |> Phoenix.ConnTest.init_test_session(%{})
        |> AshAuthentication.Plug.Helpers.store_in_session(user)

      # The waiver names the token it was earned with (`SignInMarker`).
      {:ok, %{"jti" => jti}} =
        AshAuthentication.Jwt.peek(Plug.Conn.get_session(conn, "user_token"))

      conn = Plug.Test.init_test_session(conn, %{"totp_recovery_login" => jti})

      {:ok, lv, html} = live(conn, ~p"/editor/settings")
      assert html =~ "You signed in with a recovery code."

      lv |> element("button", "Set up a new authenticator") |> render_click()
      html = render(lv)
      assert html =~ "totp-qr"
      # The enabled-state forms step aside while the new factor is enrolled.
      refute has_element?(lv, "#disable-totp-form")

      # No current code: the one thing this user cannot produce.
      lv |> form("#confirm-totp-form", %{"code" => current_code(user)}) |> render_submit()

      assert render(lv) =~ "Two-factor authentication is now on."
      new_secret = reload(user).totp_secret
      refute is_nil(new_secret)
      refute new_secret == old_secret
    end

    test "an ordinary sign-in is not offered re-enrolment", %{conn: conn} do
      user = authed_user(:editor)
      {:ok, user} = Accounts.setup_totp(user, %{}, actor: user)
      code = TwoFactorFixtures.current_code(user.totp_pending_secret)
      {:ok, user} = Accounts.confirm_totp(user, %{code: code}, actor: user)

      {:ok, lv, html} = live(log_in(conn, user), ~p"/editor/settings")
      refute html =~ "You signed in with a recovery code."
      refute has_element?(lv, "button", "Set up a new authenticator")
    end

    # #727. The budget is only half the fix: a spent budget that reports "that
    # code isn't valid" sends a user to type five more codes into a bucket with
    # nothing left, which is the opposite of the advice they need. The wiring
    # from `SecondFactorThrottled` to the flash is what makes the difference
    # visible, and it is one pattern match away from silently falling back.
    test "a spent budget says so, rather than blaming the code", %{conn: conn} do
      alias KilnCMS.Accounts.AccountThrottle

      user = authed_user(:editor)
      {:ok, user} = Accounts.setup_totp(user, %{}, actor: user)
      code = TwoFactorFixtures.current_code(user.totp_pending_secret)
      {:ok, user} = Accounts.confirm_totp(user, %{code: code}, actor: user)

      {:ok, lv, _html} = live(log_in(conn, user), ~p"/editor/settings")

      # Spend the real budget from outside the LiveView, so this asserts on the
      # message rather than on the number. In one charge rather than a loop of
      # single ones: the test env raises this budget to a million, and since
      # #1619 each charge is a database round trip.
      budget =
        Application.get_env(:kiln_cms, AccountThrottle, [])[:second_factor_budget] ||
          AccountThrottle.defaults()[:second_factor_budget]

      window =
        Application.get_env(:kiln_cms, AccountThrottle, [])[:second_factor_window] ||
          AccountThrottle.defaults()[:second_factor_window]

      KilnCMS.Accounts.ThrottleStore.hit(
        "2fa",
        AccountThrottle.digest(user.id),
        window,
        budget,
        budget
      )

      assert {:deny, _} = AccountThrottle.consume_second_factor(user.id)

      # Submitting a *correct* code: the throttle is what refuses it, so a
      # "check your authenticator" message would be plainly wrong.
      html =
        lv |> form("#disable-totp-form", %{"code" => current_code(user)}) |> render_submit()

      assert html =~ "Too many attempts"
      refute html =~ "isn&#39;t valid"
      # ...and it really was refused.
      refute is_nil(reload(user).totp_secret)

      on_exit(fn -> AccountThrottle.forgive_second_factor(user.id) end)
    end
  end

  # #2142: "Your access" — the tier this page was reached with on this site, as
  # the policies resolve it, and when a temporary one ends.
  describe "your access" do
    test "a viewer with a live editor grant sees it, its end, and what that ends",
         %{conn: conn} do
      user = authed_user(:viewer, %{granted_role: :editor, granted_role_expires_at: in_hours(5)})
      {:ok, view, _html} = conn |> log_in(user) |> live(~p"/editor/settings")

      assert access_tier(view) == "Editor"
      assert has_element?(view, "#settings-access-role", "On this site:")
      assert has_element?(view, "#settings-access-role-grant", "Editor is temporary: until")
      assert has_element?(view, "#settings-access-role-grant", "then Viewer.")
      assert has_element?(view, "#settings-access", "Your access to this console ends at")
    end

    test "an editor with a live admin grant on their membership", %{conn: conn} do
      user = authed_user(:viewer)

      seed_membership(user, %{
        role: :editor,
        granted_role: :admin,
        granted_role_expires_at: in_hours(5)
      })

      {:ok, view, _html} = conn |> log_in(user) |> live(~p"/editor/settings")

      assert access_tier(view) == "Admin"
      assert has_element?(view, "#settings-access-role-grant", "then Editor.")
      refute has_element?(view, "#settings-access", "ends at")
      refute has_element?(view, "#settings-access-role", "platform admin")
    end

    test "a standing platform admin is labelled so, with nothing temporary", %{conn: conn} do
      {:ok, view, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor/settings")

      assert access_tier(view) == "Admin"
      assert has_element?(view, "#settings-access-role", "platform admin")
      refute has_element?(view, "#settings-access-role-grant")
    end

    test "a membership-less editor on the default site gets their account role",
         %{conn: conn} do
      {:ok, view, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor/settings")

      assert access_tier(view) == "Editor"
      refute has_element?(view, "#settings-access-role-grant")
    end

    # A temporary platform admin whose membership grant expires first is a
    # viewer when the platform grant ends — and loses the console then.
    test "a membership grant that ends first is not where the tier lands", %{conn: conn} do
      user = authed_user(:viewer, %{granted_role: :admin, granted_role_expires_at: in_hours(5)})

      seed_membership(user, %{
        role: :viewer,
        granted_role: :editor,
        granted_role_expires_at: in_hours(2)
      })

      {:ok, view, _html} = conn |> log_in(user) |> live(~p"/editor/settings")

      assert access_tier(view) == "Admin"
      assert has_element?(view, "#settings-access-role-grant", "then Viewer.")
      refute has_element?(view, "#settings-access-role-grant", "Editor")
      assert has_element?(view, "#settings-access", "Your access to this console ends at")
    end

    test "a membership grant that outlasts the platform one is a second step",
         %{conn: conn} do
      platform_until = in_hours(5)
      member_until = in_hours(9)

      user =
        authed_user(:viewer, %{granted_role: :admin, granted_role_expires_at: platform_until})

      seed_membership(user, %{
        role: :viewer,
        granted_role: :editor,
        granted_role_expires_at: member_until
      })

      {:ok, view, _html} = conn |> log_in(user) |> live(~p"/editor/settings")
      line = view |> element("#settings-access-role-grant") |> render()

      assert access_tier(view) == "Admin"

      assert line =~
               "Admin is temporary: until #{KilnCMSWeb.RoleGrantForm.format(platform_until)}"

      assert line =~
               "then Editor until #{KilnCMSWeb.RoleGrantForm.format(member_until)}, then Viewer."

      # Console access ends with the second step, not the first.
      assert has_element?(
               view,
               "#settings-access",
               "ends at #{KilnCMSWeb.RoleGrantForm.format(member_until)}"
             )
    end

    test "a temporary platform admin who is admin here anyway is not temporary",
         %{conn: conn} do
      user = authed_user(:viewer, %{granted_role: :admin, granted_role_expires_at: in_hours(5)})
      seed_membership(user, %{role: :admin})

      {:ok, view, _html} = conn |> log_in(user) |> live(~p"/editor/settings")

      assert access_tier(view) == "Admin"
      refute has_element?(view, "#settings-access-role-grant")
      refute has_element?(view, "#settings-access", "ends at")
    end

    test "shows only the signed-in user's access", %{conn: conn} do
      colleague =
        authed_user(:editor, %{granted_role: :admin, granted_role_expires_at: in_hours(5)})

      {:ok, view, html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor/settings")

      assert access_tier(view) == "Editor"
      refute has_element?(view, "#settings-access-role-grant")
      refute html =~ to_string(colleague.email)
    end
  end
end
