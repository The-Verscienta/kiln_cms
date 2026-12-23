defmodule KilnCMSWeb.AdminAllowlistControllerTest do
  @moduledoc """
  `POST /editor/admin-allowlist/confirm` (#2494): applies a pending admin
  allowlist when the request comes from an address the new list admits, for
  any admin of the site, behind the active list's gate; and refuses the rest
  with a flash, changing nothing.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Security

  @password "password1234!"
  @me {203, 0, 113, 7}

  setup do
    %{site: org("aalctl")}
  end

  defp member(site, role) do
    email = "aalctl-#{role}-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(Accounts.User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :viewer
    })
    |> tap(
      &Ash.Seed.seed!(Accounts.OrgMembership, %{
        organization_id: site.id,
        user_id: &1.id,
        role: role
      })
    )
    |> then(fn _user ->
      {:ok, user} =
        AshAuthentication.Strategy.action(
          AshAuthentication.Info.strategy!(Accounts.User, :password),
          :sign_in,
          %{"email" => email, "password" => @password},
          []
        )

      user
    end)
  end

  defp from(conn, site, address, user) do
    conn = Plug.Test.put_peer_data(conn, %{address: address, port: 1, ssl_cert: nil})

    %Plug.Conn{conn | remote_ip: address}
    |> org_conn(site)
    |> Phoenix.ConnTest.init_test_session(%{})
    |> then(&if(user, do: AshAuthentication.Plug.Helpers.store_in_session(&1, user), else: &1))
  end

  defp row(site) do
    {:ok, [row]} =
      CMS.list_site_admin_allowlist(
        actor: KilnCMS.SystemActor.new(:operator),
        tenant: site.id,
        authorize_with: :error
      )

    row
  end

  defp hold!(site, cidrs, saving_from \\ @me) do
    {:ok, row} =
      CMS.save_site_admin_allowlist(%{cidrs: cidrs},
        actor: member(site, :admin),
        tenant: site.id,
        context: %{client_ip: saving_from}
      )

    assert row.pending_at
    row
  end

  defp confirm(conn, site, address, user, pending_at) do
    conn
    |> from(site, address, user)
    |> post(~p"/editor/admin-allowlist/confirm", %{
      "pending_at" => DateTime.to_iso8601(pending_at)
    })
  end

  defp confirmed_events(site) do
    Security.list_events!(actor: member(site, :admin), tenant: site.id, page: [limit: 50])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :admin_allowlist_confirmed))
  end

  test "an admin on the new list confirms it; it applies, and they are recorded", %{
    conn: conn,
    site: site
  } do
    held = hold!(site, ["203.0.113.0/24"])
    other_admin = member(site, :admin)

    conn = confirm(conn, site, {203, 0, 113, 50}, other_admin, held.pending_at)

    assert redirected_to(conn) == "/editor/admin-allowlist"
    assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "confirmed"
    assert row(site).cidrs == ["203.0.113.0/24"]
    assert is_nil(row(site).pending_at)

    assert [event] = confirmed_events(site)
    assert event.actor_id == other_admin.id
    assert event.ip == "203.0.113.50"
  end

  test "from an address the new list leaves out, it is refused and nothing changes", %{
    conn: conn,
    site: site
  } do
    # The active list admits both networks; the new one only the first.
    {:ok, _} =
      KilnCMS.AdminAllowlistFixtures.apply_admin_allowlist(
        %{cidrs: ["203.0.113.0/24", "198.51.100.0/24"]},
        actor: member(site, :admin),
        tenant: site.id,
        context: %{client_ip: @me}
      )

    held = hold!(site, ["203.0.113.0/24"])

    conn = confirm(conn, site, {198, 51, 100, 9}, member(site, :admin), held.pending_at)

    assert redirected_to(conn) == "/editor/admin-allowlist"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "198.51.100.9"
    assert row(site).cidrs == ["203.0.113.0/24", "198.51.100.0/24"]
    assert row(site).pending_cidrs == ["203.0.113.0/24"]
    # Only the setup's own confirmation of the active list.
    assert [%{metadata: %{"count" => 2}}] = confirmed_events(site)
  end

  test "an editor is refused", %{conn: conn, site: site} do
    held = hold!(site, ["203.0.113.0/24"])

    conn = confirm(conn, site, @me, member(site, :editor), held.pending_at)

    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "permission"
    assert row(site).cidrs == []
  end

  test "signed out, it sends to sign-in and changes nothing", %{conn: conn, site: site} do
    held = hold!(site, ["203.0.113.0/24"])

    conn = confirm(conn, site, @me, nil, held.pending_at)

    assert redirected_to(conn) =~ "/sign-in"
    assert row(site).cidrs == []
  end

  test "a list replaced since the page loaded is refused", %{conn: conn, site: site} do
    shown = hold!(site, ["203.0.113.0/24"])
    _replaced = hold!(site, ["203.0.113.0/25"])

    conn = confirm(conn, site, @me, member(site, :admin), shown.pending_at)

    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "changed after you loaded"
    assert row(site).cidrs == []
  end

  test "with nothing pending it says so", %{conn: conn, site: site} do
    conn = confirm(conn, site, @me, member(site, :admin), DateTime.utc_now())
    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "no pending list"
  end

  test "it sits behind the active list: from outside it, the gate refuses first", %{
    conn: conn,
    site: site
  } do
    {:ok, _} =
      KilnCMS.AdminAllowlistFixtures.apply_admin_allowlist(%{cidrs: ["203.0.113.0/24"]},
        actor: member(site, :admin),
        tenant: site.id,
        context: %{client_ip: @me}
      )

    held = hold!(site, ["203.0.113.0/25"])

    conn = confirm(conn, site, {198, 51, 100, 9}, member(site, :admin), held.pending_at)

    assert conn.status == 403
    assert row(site).pending_cidrs == ["203.0.113.0/25"]
  end
end
