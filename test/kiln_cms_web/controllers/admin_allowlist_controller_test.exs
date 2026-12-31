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
  alias KilnCMSWeb.AdminAllowlistConfirmation, as: Confirmation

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

  # What the page's form posts. `:live` is the address of the page's live
  # connection (the request's unless given), `:token` replaces its whole token.
  defp confirm(conn, site, address, user, pending_at, opts \\ []) do
    token =
      Keyword.get_lazy(opts, :token, fn ->
        user && Confirmation.sign(user.id, site.id, pending_at, Keyword.get(opts, :live, address))
      end)

    conn
    |> from(site, address, user)
    |> post(~p"/editor/admin-allowlist/confirm", %{
      "pending_at" => DateTime.to_iso8601(pending_at),
      "live_address" => token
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

  describe "the live connection's address (#3941)" do
    @unchecked "check the address of this page"

    test "a missing, forged, expired or mangled token is refused", %{conn: conn, site: site} do
      held = hold!(site, ["203.0.113.0/24"])
      admin = member(site, :admin)
      good = Confirmation.sign(admin.id, site.id, held.pending_at, @me)

      expired =
        Confirmation.sign(admin.id, site.id, held.pending_at, @me,
          signed_at: System.system_time(:second) - 601
        )

      for token <- [nil, "", "forged", good <> "x", %{"a" => "b"}, expired] do
        conn = confirm(conn, site, @me, admin, held.pending_at, token: token)

        assert redirected_to(conn) == "/editor/admin-allowlist"
        assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ @unchecked
      end

      assert row(site).cidrs == []
      assert row(site).pending_cidrs == ["203.0.113.0/24"]
      assert confirmed_events(site) == []

      # The control: the same request with the page's own token goes through.
      conn = confirm(conn, site, @me, admin, held.pending_at, token: good)
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "confirmed"
    end

    test "another admin's, another site's and another list's token are refused", %{
      conn: conn,
      site: site
    } do
      held = hold!(site, ["203.0.113.0/24"])
      admin = member(site, :admin)
      earlier = DateTime.add(held.pending_at, -1, :microsecond)

      for token <- [
            Confirmation.sign(member(site, :admin).id, site.id, held.pending_at, @me),
            Confirmation.sign(admin.id, org("aalctl-b").id, held.pending_at, @me),
            Confirmation.sign(admin.id, site.id, earlier, @me)
          ] do
        conn = confirm(conn, site, @me, admin, held.pending_at, token: token)
        assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ @unchecked
      end

      assert row(site).cidrs == []
    end

    test "a live connection the new list leaves out is refused, naming it", %{
      conn: conn,
      site: site
    } do
      held = hold!(site, ["203.0.113.0/24"])
      v6 = {0x2001, 0xDB8, 0, 0, 0, 0, 0, 9}

      conn = confirm(conn, site, @me, member(site, :admin), held.pending_at, live: v6)

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "2001:db8::9"
      assert row(site).cidrs == []
    end

    test "a socket whose client can't be told is refused, whatever the request's address", %{
      conn: conn,
      site: site
    } do
      held = hold!(site, ["203.0.113.0/24"])
      conn = confirm(conn, site, @me, member(site, :admin), held.pending_at, live: :refused)

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Fix the proxy setup"
      assert row(site).cidrs == []
      assert row(site).pending_at
    end

    test "a socket that cannot see its client says so, and the request decides", %{
      conn: conn,
      site: site
    } do
      held = hold!(site, ["203.0.113.0/24"])
      conn = confirm(conn, site, @me, member(site, :admin), held.pending_at, live: :unseen)

      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "confirmed"
      assert row(site).cidrs == ["203.0.113.0/24"]
    end
  end

  test "when the current list changed since, it says to save again (#3941)", %{
    conn: conn,
    site: site
  } do
    held = hold!(site, ["203.0.113.0/24"])

    KilnCMS.Repo.query!(
      "UPDATE site_admin_allowlist SET restrict_sign_in = false WHERE org_id = $1",
      [Ecto.UUID.dump!(site.id)]
    )

    conn = confirm(conn, site, @me, member(site, :admin), held.pending_at)

    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Save the new list again"
    assert row(site).cidrs == []
  end

  test "the page a refused collaboration connection settles on is a 403 of its own (#3941)", %{
    conn: conn,
    site: site
  } do
    for user <- [nil, member(site, :editor)] do
      html = conn |> from(site, @me, user) |> get(~p"/editor/collaboration-refused")
      assert html_response(html, 403) =~ "Editing together isn&#39;t available from this network"
      assert get_resp_header(html, "cache-control") |> Enum.join() =~ "no-store"
    end
  end

  describe "the page a refused live connection settles on (#4093)" do
    test "names the cause to anyone the gate admits, and nothing else", %{conn: conn, site: site} do
      CMS.save_site_admin_allowlist!(%{cidrs: []}, actor: member(site, :admin), tenant: site.id)

      for user <- [nil, member(site, :editor)],
          {query, title} <- [
            {"", "The console can&#39;t connect from this network"},
            {"?reason=unavailable", "Kiln can&#39;t check this connection right now"},
            {"?reason=stale", "Kiln can&#39;t check this connection right now"},
            {"?reason=%3Cb%3Eother", "The console can&#39;t connect from this network"},
            {"?reason[]=stale", "The console can&#39;t connect from this network"}
          ] do
        conn = conn |> from(site, @me, user) |> get("/editor/connection-refused" <> query)
        html = html_response(conn, 403)

        # The tab and the heading say the same.
        assert html =~ ~r/<title>\s*#{Regex.escape(title)}\s*<\/title>/
        assert html =~ ~r/<h1[^>]*>\s*#{Regex.escape(title)}\s*<\/h1>/
        assert html =~ ~s(href="/editor")
        refute html =~ "203.0.113.7"
        refute html =~ "other"
        # Nothing on it connects or loads again.
        refute html =~ "<script"
        refute html =~ "http-equiv"
        refute html =~ "data-phx"
        assert get_resp_header(conn, "refresh") == []
        assert get_resp_header(conn, "cache-control") |> Enum.join() =~ "no-store"
      end
    end

    test "is behind the list itself", %{conn: conn, site: site} do
      {:ok, _} =
        KilnCMS.AdminAllowlistFixtures.apply_admin_allowlist(%{cidrs: ["203.0.113.0/24"]},
          actor: member(site, :admin),
          tenant: site.id,
          context: %{client_ip: @me}
        )

      outside = conn |> from(site, {198, 51, 100, 9}, nil) |> get("/editor/connection-refused")
      assert html_response(outside, 403) =~ "Not available from this network"
    end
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
