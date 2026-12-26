defmodule KilnCMSWeb.ConsoleOriginLiveTest do
  @moduledoc """
  The platform-admin pages while the console shares an origin with several
  organizations' sites (threat model, residual 16; ADR 0093): each shows the
  shared notice, and a write event, clicked or forged, is answered with the
  refusal's flash and writes nothing.

  "Shared origin" is the suite's configuration (no `KILN_CONSOLE_HOST`) plus a
  second organization in the test's sandbox; the seam
  (`KilnCMS.ConsoleOriginHelpers`) stands in for a console host where a page
  must first load something the refusal hides. The LiveView reads it through
  `$callers`, so forgetting it mid-test turns the refusal back on.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.ConsoleOriginHelpers

  @password "password123456"
  @refused "That&#39;s off while the console shares its address"

  defp seeded(role) do
    Ash.Seed.seed!(User, %{
      email: "col-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp signed_in(role) do
    user = seeded(role)

    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => to_string(user.email), "password" => @password},
        []
      )

    signed_in
  end

  defp second_org! do
    Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
      name: "Second #{System.unique_integer([:positive])}",
      slug: "colive-#{System.unique_integer([:positive])}",
      status: :active
    })
  end

  defp member!(user, org_id, attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.OrgMembership,
      Map.merge(%{user_id: user.id, organization_id: org_id, role: :viewer}, attrs)
    )
  end

  defp reload_membership(m),
    do: Accounts.get_org_membership!(m.user_id, m.organization_id, authorize?: false)

  defp second_org_id, do: Process.get(:col_second_org)

  setup %{conn: conn} do
    # The System page asks for updates at mount; it gets an answer, not a crash.
    Req.Test.stub(Kiln.Updates, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)
    admin = signed_in(:admin)

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    %{conn: conn, admin: admin}
  end

  describe "with one organization" do
    test "no page shows the notice", %{conn: conn} do
      # /editor/mail last: its mount inserts the global mail-settings
      # singleton, which every other async test that touches it then waits
      # on until this test ends (#3146).
      for path <- ~w(/editor/accounts /editor/api-keys /editor/system /editor/mail) do
        {:ok, view, _html} = live(conn, path)
        refute has_element?(view, "#console-origin-notice"), path
      end
    end
  end

  describe "under a shared origin" do
    setup do
      Process.put(:col_second_org, second_org!().id)
      :ok
    end

    test "every platform-admin page shows the notice", %{conn: conn} do
      # /editor/mail last, for the reason above (#3146).
      for path <-
            ~w(/editor/accounts /editor/api-keys /editor/billing /editor/content-signing
               /editor/system /editor/team
               /editor/backups/schedules /editor/backups/settings /editor/backups/setup
               /editor/security-alerts /editor/mail) do
        {:ok, view, _html} = live(conn, path)
        assert has_element?(view, "#console-origin-notice"), path
      end
    end

    test "granting a role is refused, and nothing is written", %{conn: conn} do
      subject = seeded(:viewer)

      # The account page has to load the account, a read the refusal hides.
      ConsoleOriginHelpers.declare_console_host()
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")
      ConsoleOriginHelpers.forget_console_host()

      html =
        view
        |> form("#grant-form", %{"grant" => %{"role" => "editor", "hours" => "24"}})
        |> render_submit()

      assert html =~ @refused
      assert is_nil(Accounts.get_user!(subject.id, authorize?: false).granted_role)
    end

    test "another account's page doesn't open, so its role can't be ended there", %{conn: conn} do
      subject = seeded(:viewer)

      Ash.Seed.update!(subject, %{
        granted_role: :editor,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

      # No seam: the account is a personal-data read the refusal hides, so
      # the page sends the admin back to the register.
      assert {:error, {:live_redirect, %{to: "/editor/accounts"}}} =
               live(conn, ~p"/editor/accounts/#{subject.id}")

      assert Accounts.get_user!(subject.id, authorize?: false).granted_role == :editor
    end

    test "minting a key is refused, and no key is made", %{conn: conn, admin: admin} do
      {:ok, view, _html} = live(conn, ~p"/editor/api-keys")
      assert has_element?(view, "#new-api-key-form button[type=submit][disabled]")

      html = render_submit(view, "mint", %{"user_id" => admin.id, "name" => "x", "days" => "30"})

      assert html =~ @refused
      refute html =~ "copy it now"
      assert Accounts.list_api_keys!(admin.id, authorize?: false) == []
    end

    test "the Team page lists this site's rows, and removes, revokes and ends a tier", %{
      conn: conn
    } do
      site = Accounts.default_org_id()
      other_site = Accounts.get_organization!(second_org_id(), authorize?: false)

      # Each member also belongs to the other site, so a removal leaves a
      # membership behind (`Validations.RemovalReducesPower`).
      kept = seeded(:viewer)
      removed = seeded(:viewer)
      member!(kept, other_site.id)
      member!(removed, other_site.id)

      tiered =
        member!(kept, site, %{
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        })

      to_remove = member!(removed, site)
      elsewhere = member!(seeded(:viewer), other_site.id)

      invitation =
        Accounts.invite_to_org!(%{organization_id: site, email: "col-inv@example.com"},
          authorize?: false
        )

      foreign_invitation =
        Accounts.invite_to_org!(%{organization_id: other_site.id, email: "col-far@example.com"},
          authorize?: false
        )

      {:ok, view, html} = live(conn, ~p"/editor/team")
      assert has_element?(view, "#console-origin-notice")
      assert has_element?(view, "#member-#{tiered.id}")
      assert has_element?(view, "#member-#{to_remove.id}")
      refute has_element?(view, "#member-#{elsewhere.id}")
      assert html =~ "Hidden account"
      assert html =~ "col-inv@example.com"
      refute html =~ "col-far@example.com"

      render_click(view, "revoke_member_role", %{"id" => tiered.id})
      assert is_nil(reload_membership(tiered).granted_role)

      render_click(view, "remove_member", %{"id" => to_remove.id})
      assert Accounts.list_memberships_for_user!(removed.id, authorize?: false) |> length() == 1

      render_click(view, "revoke_invitation", %{"id" => invitation.id})
      assert Accounts.list_invitations_for_org!(site, authorize?: false) == []

      # Another site's rows aren't this page's: a forged id does nothing.
      render_click(view, "revoke_invitation", %{"id" => foreign_invitation.id})
      assert [_] = Accounts.list_invitations_for_org!(other_site.id, authorize?: false)
    end

    test "a test send is refused", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor/mail")

      html = render_submit(view, "send_test", %{"test" => %{"to" => "anyone@example.com"}})

      assert html =~ @refused
      refute_received {:email, _}
    end

    test "flushing the delivery cache is refused", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor/system")
      html = render_click(view, "flush-cache", %{})

      assert html =~ @refused
      refute html =~ "Delivery cache flushed"
    end

    # The API's trigger is allowed here (#3863): it takes a bearer token only.
    # This one runs on the session a script could ride.
    test "checking the plugins now is refused", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor/system")
      assert render_click(view, "check-plugins-now", %{}) =~ @refused
    end

    test "the refusal is asked again at the click", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor/system")
      assert has_element?(view, "#console-origin-notice")

      ConsoleOriginHelpers.declare_console_host()
      html = render_click(view, "flush-cache", %{})

      assert html =~ "Delivery cache flushed"
      refute has_element?(view, "#console-origin-notice")
    end
  end
end
