defmodule KilnCMSWeb.InstanceSecurityLogLiveTest do
  @moduledoc """
  The instance security log page and its CSV (#2541): platform admins only.
  The default site's admin, who clears the console's per-site admin gate, is
  turned away by the page and refused the download; a platform admin reads and
  exports. A canceled backup is shown here and not in the default site's log.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.Security

  @moduletag :capture_log
  @password "password1234!"

  describe "page access" do
    test "redirects an anonymous visitor to sign-in", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} =
               live(conn, ~p"/editor/instance-security-log")
    end

    test "turns away the default site's admin, who is no platform admin", %{conn: conn} do
      record!(%{actor_label: "ops@example.com"})
      user = default_site_admin()

      # The premise: they clear the route's per-site admin gate.
      assert Accounts.Scoping.effective_tier(user, Accounts.default_org_id()) == :admin

      assert {:error, {:live_redirect, %{to: "/access-denied?needs=platform"}}} =
               conn |> log_in(user) |> live(~p"/editor/instance-security-log")
    end

    test "a platform admin sees the events, filters by type and actor", %{conn: conn} do
      record!(%{
        actor_id: Ecto.UUID.generate(),
        actor_label: "ops@example.com",
        ip: "203.0.113.7",
        target_type: "backup_run"
      })

      {:ok, lv, html} =
        conn |> log_in(authed_user(:admin)) |> live(~p"/editor/instance-security-log")

      assert html =~ "Instance security log"
      assert html =~ "Backup canceled"
      assert html =~ "ops@example.com"
      assert html =~ "203.0.113.7"
      assert has_element?(lv, "#instance-security-log-retention", "365 days")

      lv
      |> form("#instance-security-log-filters", filters: %{actor: "nobody@example.com"})
      |> render_submit()

      assert has_element?(lv, "#instance-security-log-unknown-actor")
      refute render(lv) =~ "203.0.113.7"

      lv
      |> form("#instance-security-log-filters", filters: %{actor: "OPS@example.com"})
      |> render_submit()

      assert render(lv) =~ "203.0.113.7"
    end

    test "the page closes once the platform grant expires mid-session", %{conn: conn} do
      record!(%{actor_label: "ops@example.com"})
      # Long enough for a slow sign-in and mount on a busy host to finish first.
      expires_at = DateTime.add(DateTime.utc_now(), 5, :second)

      user =
        authed_user(:editor, %{
          granted_role: :admin,
          granted_role_expires_at: expires_at
        })

      {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/instance-security-log")

      # Nobody touches it: the trail must not stay on screen either. This
      # person is no site admin without the grant, so the route's need is named.
      wait_ms = max(DateTime.diff(expires_at, DateTime.utc_now(), :millisecond), 0)
      assert_redirect(lv, "/access-denied?needs=admin", wait_ms + 2_000)
    end

    test "an event is refused for a user who is no platform admin" do
      # The page's own check, which does not depend on the page being closed.
      expired = %{
        role: :editor,
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
      }

      socket = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, flash: %{}, current_user: expired}
      }

      assert {:noreply, socket} =
               KilnCMSWeb.InstanceSecurityLogLive.handle_event(
                 "filter",
                 %{"filters" => %{"type" => "backup_canceled"}},
                 socket
               )

      assert Phoenix.Flash.get(socket.assigns.flash, :error) =~
               "Only platform administrators can view the instance security log."
    end
  end

  describe "where a canceled backup shows" do
    test "the site log links here for a platform admin only", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor/security-log")
      assert has_element?(lv, "#security-log-instance-link")

      {:ok, lv, _html} = conn |> log_in(default_site_admin()) |> live(~p"/editor/security-log")
      refute has_element?(lv, "#security-log-instance-link")
    end

    test "the default site's admin does not see an instance event in their log", %{conn: conn} do
      record!(%{actor_label: "ops-secret@example.com"})

      {:ok, _lv, html} = conn |> log_in(default_site_admin()) |> live(~p"/editor/security-log")
      refute html =~ "ops-secret@example.com"
      refute html =~ "Backup canceled"
    end
  end

  describe "metadata lines (#2843)" do
    test "a platform admin reads an instance event's metadata, filtered by its allowlist", %{
      conn: conn
    } do
      event =
        record!(%{
          type: :backup_destination_tested,
          metadata: %{"name" => "<b>offsite</b>", "kind" => "s3", "ok" => false}
        })

      KilnCMS.Repo.query!("UPDATE instance_security_events SET metadata = $1 WHERE id = $2", [
        %{"name" => "<b>offsite</b>", "kind" => "s3", "ok" => false, "secret" => "hunter2"},
        Ecto.UUID.dump!(event.id)
      ])

      {:ok, lv, _html} =
        conn |> log_in(authed_user(:admin)) |> live(~p"/editor/instance-security-log")

      list = "#instance-security-event-#{event.id}-metadata"
      assert has_element?(lv, "#{list} [data-key=kind] dd", "s3")
      assert has_element?(lv, "#{list} [data-key=ok] dd", "No")
      row = lv |> element("#instance-security-event-#{event.id}") |> render()
      assert row =~ "&lt;b&gt;offsite&lt;/b&gt;"
      refute row =~ "hunter2"
    end
  end

  describe "CSV" do
    test "a platform admin downloads the instance log", %{conn: conn} do
      record!(%{actor_label: "ops@example.com", ip: "203.0.113.7"})

      conn =
        conn
        |> log_in(authed_user(:admin))
        |> get(~p"/editor/instance-security-log/export.csv")

      assert response(conn, 200)

      assert [disposition] = get_resp_header(conn, "content-disposition")
      assert disposition =~ "instance-security-log-"
      assert conn.resp_body =~ "backup_canceled"
      assert conn.resp_body =~ "ops@example.com"
      assert conn.resp_body =~ "203.0.113.7"
    end

    test "the CSV's last column is the event's metadata as JSON (#2843)", %{conn: conn} do
      record!(%{
        type: :backup_destination_tested,
        actor_label: "ops@example.com",
        metadata: %{"name" => "offsite", "kind" => "s3", "ok" => true}
      })

      body =
        conn
        |> log_in(authed_user(:admin))
        |> get(~p"/editor/instance-security-log/export.csv")
        |> response(200)

      [header, row | _rest] = body |> String.trim_leading("\uFEFF") |> String.split("\r\n")
      assert header == "time,type,actor,target_type,target_id,ip,user_agent,metadata"
      assert [_csv, json] = Regex.run(~r/,"(\{.*\})"$/, row)
      decoded = json |> String.replace("\"\"", "\"") |> Jason.decode!()
      assert decoded == %{"name" => "offsite", "kind" => "s3", "ok" => true}
    end

    test "the default site's admin and anonymous callers are refused", %{conn: conn} do
      record!(%{actor_label: "ops-secret@example.com"})

      for c <- [log_in(conn, default_site_admin()), conn] do
        c = get(c, ~p"/editor/instance-security-log/export.csv")
        assert json_response(c, 403)["error"] == "admin_required"
        refute c.resp_body =~ "ops-secret@example.com"
      end
    end

    test "the download is recorded in the instance log, never a site's (#4042)", %{conn: conn} do
      record!(%{actor_label: "ops@example.com"})
      admin = authed_user(:admin)
      path = ~p"/editor/instance-security-log/export.csv"

      assert conn |> log_in(admin) |> get(path) |> response(200)
      assert build_conn() |> log_in(admin) |> head(path) |> response(200)
      assert build_conn() |> log_in(default_site_admin()) |> get(path) |> json_response(403)

      assert [event] =
               Security.list_instance_events!(%{type: :security_log_exported}, authorize?: false)

      assert event.metadata == %{"format" => "csv", "rows" => 1, "outcome" => "complete"}
      assert event.actor_id == admin.id
      assert is_binary(event.ip)

      assert Security.list_events!(%{type: :security_log_exported},
               authorize?: false,
               tenant: Accounts.default_org_id()
             ) == []
    end

    test "the site CSV does not carry an instance event", %{conn: conn} do
      record!(%{actor_label: "ops-secret@example.com"})

      conn =
        conn |> log_in(default_site_admin()) |> get(~p"/editor/security-log/export.csv")

      assert response(conn, 200)
      refute conn.resp_body =~ "ops-secret@example.com"
    end
  end

  defp record!(attrs) do
    Security.record_instance_event!(Map.merge(%{type: :backup_canceled}, attrs),
      actor: Security.system()
    )
  end

  defp default_site_admin do
    user = authed_user(:editor)

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      user_id: user.id,
      organization_id: Accounts.default_org_id(),
      role: :admin
    })

    user
  end

  defp authed_user(role, attrs \\ %{}) do
    email = "instlog-#{role}-#{System.unique_integer([:positive])}@example.com"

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
end
