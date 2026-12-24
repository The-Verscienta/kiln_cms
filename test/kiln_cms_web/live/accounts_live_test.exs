defmodule KilnCMSWeb.AccountsLiveTest do
  @moduledoc "The instance-wide account register (`/editor/accounts`)."
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.{Scoping, User}
  alias KilnCMS.Test.AccessibleNames
  alias KilnCMS.Test.ShadowTable

  @password "password123456"

  defp seeded(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "accounts-live-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp authed_user(role) do
    user = seeded(role)
    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{
          "email" => to_string(user.email),
          "password" => @password
        },
        []
      )

    signed_in
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp in_hours(hours), do: DateTime.add(DateTime.utc_now(), hours, :hour)

  defp reread(user), do: Accounts.get_user!(user.id, authorize?: false)

  @gated hd(KilnCMS.CMS.Audiences.gated())

  defp seed_org do
    Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
      name: "Accounts Site #{System.unique_integer([:positive])}",
      slug: "accountslive-#{System.unique_integer([:positive])}",
      status: :active
    })
  end

  defp member_of(user, org_id, role \\ :viewer) do
    Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
      user_id: user.id,
      organization_id: org_id,
      role: role
    })
  end

  defp membership_on(user, org_id) do
    user.id
    |> Accounts.list_memberships_for_user!(authorize?: false)
    |> Enum.find(&(&1.organization_id == org_id))
  end

  defp gated_page(admin, org_id) do
    {:ok, page} =
      KilnCMS.CMS.create_page(
        %{title: "Gated", slug: "gated-#{System.unique_integer([:positive])}", audience: @gated},
        actor: admin,
        tenant: org_id
      )

    {:ok, published} = KilnCMS.CMS.publish_page(page, %{}, actor: admin, tenant: org_id)
    published
  end

  # Through the real read policy, as the account itself.
  defp can_read?(reader, page, org_id) do
    case KilnCMS.CMS.get_page(page.id,
           actor: reread(reader),
           tenant: org_id,
           not_found_error?: false
         ) do
      {:ok, %{id: id}} -> id == page.id
      _ -> false
    end
  end

  defp checked_audiences(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find("#audiences-form input[type=checkbox][checked]")
    |> Enum.map(fn input ->
      [name] = Floki.attribute(input, "name")
      String.replace(name, ~r/^audiences\[audience_(.*)\]$/, "\\1")
    end)
  end

  # A registration on the default site in `status`, as the queue (or a rejection)
  # leaves it, holding `audiences`.
  defp registration(status, audiences \\ []) do
    applicant = seeded(:viewer)

    row =
      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        user_id: applicant.id,
        organization_id: Accounts.default_org_id(),
        role: :viewer,
        audiences: audiences,
        status: status
      })

    {applicant, row}
  end

  defp tick(view, audience) do
    view
    |> form("#audiences-form", %{"audiences" => %{"audience_#{audience}" => "true"}})
    |> render_submit()
  end

  defp save_unchanged(view), do: view |> form("#audiences-form") |> render_submit()

  defp flash_text(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find("#flash-info p")
    |> Floki.text()
    |> String.trim()
  end

  describe "authorization" do
    test "anonymous users are redirected to sign-in", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/editor/accounts")
    end

    test "editors are turned away", %{conn: conn} do
      conn = log_in(conn, authed_user(:editor))

      assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
               live(conn, ~p"/editor/accounts")
    end
  end

  describe "the register" do
    setup %{conn: conn} do
      %{conn: log_in(conn, authed_user(:admin)), other: seeded(:editor, %{name: "Dana Reed"})}
    end

    test "lists registered accounts with their role", %{conn: conn, other: other} do
      {:ok, _view, html} = live(conn, ~p"/editor/accounts")

      assert html =~ to_string(other.email)
      assert html =~ "Dana Reed"
      assert html =~ "editor"
    end

    test "each row's Manage link names its account (#1774)", %{conn: conn, other: other} do
      another = seeded(:viewer)
      {:ok, view, _html} = live(conn, ~p"/editor/accounts")
      html = render(view)

      for user <- [other, another] do
        assert AccessibleNames.name(html, "#account-#{user.id} a.btn") == "Manage #{user.email}"
      end

      assert AccessibleNames.repeated(html, "li[id^='account-'] a") == []
    end

    test "searches by email", %{conn: conn, other: other} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts")

      html =
        view
        |> form("#account-filters", %{"q" => to_string(other.email)})
        |> render_change()

      assert html =~ to_string(other.email)
    end

    test "search excludes non-matching accounts", %{conn: conn, other: other} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts")

      html =
        view
        |> form("#account-filters", %{"q" => "definitely-not-a-registered-address"})
        |> render_change()

      refute html =~ to_string(other.email)
      assert html =~ "No accounts match"
    end

    test "filters by role", %{conn: conn, other: other} do
      viewer = seeded(:viewer)
      {:ok, view, _html} = live(conn, ~p"/editor/accounts")

      html = view |> form("#account-filters", %{"role" => "viewer"}) |> render_change()

      assert html =~ to_string(viewer.email)
      refute html =~ to_string(other.email)
    end

    test "filters to accounts holding a temporary role", %{conn: conn, other: other} do
      admin = seeded(:admin)
      plain = seeded(:viewer)

      {:ok, _} =
        Accounts.grant_user_temporary_role(
          other,
          %{granted_role: :admin, granted_role_expires_at: in_hours(5)},
          actor: admin
        )

      {:ok, view, _html} = live(conn, ~p"/editor/accounts")
      html = view |> form("#account-filters", %{"status" => "temporary"}) |> render_change()

      assert html =~ to_string(other.email)
      refute html =~ to_string(plain.email)
    end
  end

  describe "client-shaped input" do
    setup %{conn: conn} do
      %{conn: log_in(conn, authed_user(:admin))}
    end

    # `?page[]=1` decodes to a list; it used to reach `Integer.parse/1` and crash.
    test "bracketed query parameters read as absent", %{conn: conn} do
      assert {:ok, _view, html} =
               live(conn, "/editor/accounts?page[]=2&q[]=x&role[a]=admin&status[]=erased")

      assert html =~ "Accounts"
    end

    # On the register there is no account; a pushed account event must not
    # dereference nil.
    test "account events pushed on the register are ignored", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts")

      for event <- ~w(send_password_reset sign_out_everywhere confirm_removal revoke_grant) do
        assert render_hook(view, event, %{}) =~ "Accounts"
      end

      assert render_hook(view, "page", %{"to" => ["2"]}) =~ "Accounts"
      assert render_hook(view, "save_access", %{}) =~ "Accounts"
      assert render_hook(view, "save_audiences", %{"audiences" => %{}}) =~ "Accounts"
    end
  end

  describe "one account" do
    setup %{conn: conn} do
      admin = authed_user(:admin)
      %{conn: log_in(conn, admin), admin: admin, subject: seeded(:viewer)}
    end

    test "shows the account's facts", %{conn: conn, subject: subject} do
      {:ok, _view, html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert html =~ to_string(subject.email)
      assert html =~ "Platform access"
      assert html =~ "Temporary role"
    end

    test "an unknown id redirects to the register", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/editor/accounts"}}} =
               live(conn, ~p"/editor/accounts/#{Ash.UUID.generate()}")
    end

    test "changes the standing role", %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      html = view |> form("#access-form", %{"access" => %{"role" => "editor"}}) |> render_submit()

      assert html =~ "Access updated"
      assert reread(subject).role == :editor
    end

    test "grants and then ends a temporary role", %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      html =
        view
        |> form("#grant-form", %{"grant" => %{"role" => "editor", "hours" => "24"}})
        |> render_submit()

      assert html =~ "Editor until"
      granted = reread(subject)
      assert granted.granted_role == :editor
      # The standing role is untouched — that is what makes expiry a comparison.
      assert granted.role == :viewer

      html = view |> element("button", "End it now") |> render_click()
      assert html =~ "Temporary role ended"
      assert is_nil(reread(subject).granted_role)
    end

    # "Expires after a customized period" means an arbitrary moment too, not only
    # one of the offered durations.
    test "an explicit expiry wins over the preset duration", %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")
      until = DateTime.utc_now() |> DateTime.add(11, :day) |> Calendar.strftime("%Y-%m-%dT%H:%M")

      view
      |> form("#grant-form", %{
        "grant" => %{"role" => "editor", "hours" => "24", "until" => until}
      })
      |> render_submit()

      granted = reread(subject)
      assert granted.granted_role == :editor
      # 11 days, not the 24 hours the select still carried.
      assert DateTime.diff(granted.granted_role_expires_at, DateTime.utc_now(), :day) >= 10
    end

    # Some browsers send `datetime-local` with seconds, some without; both must be
    # honoured rather than quietly falling back to the preset. A fresh account per
    # shape, so neither run has to revoke the other's grant first.
    for {label, suffix} <- [{"without seconds", ""}, {"with seconds", ":30"}] do
      test "an explicit expiry is read #{label}", %{conn: conn} do
        subject = seeded(:viewer)
        {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

        until =
          DateTime.utc_now()
          |> DateTime.add(13, :day)
          |> Calendar.strftime("%Y-%m-%dT%H:%M")
          |> Kernel.<>(unquote(suffix))

        view
        |> form("#grant-form", %{
          "grant" => %{"role" => "editor", "hours" => "24", "until" => until}
        })
        |> render_submit()

        granted = reread(subject)
        assert granted.granted_role == :editor
        assert DateTime.diff(granted.granted_role_expires_at, DateTime.utc_now(), :day) >= 12
      end
    end

    # A browser that renders `datetime-local` as a text box accepts anything. An
    # unparseable value falls back to the preset instead of becoming a nil expiry.
    test "an unparseable explicit expiry falls back to the preset", %{
      conn: conn,
      subject: subject
    } do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      view
      |> form("#grant-form", %{
        "grant" => %{"role" => "editor", "hours" => "72", "until" => "23/09/2026 14:30"}
      })
      |> render_submit()

      granted = reread(subject)
      assert granted.granted_role == :editor
      assert DateTime.diff(granted.granted_role_expires_at, DateTime.utc_now(), :hour) >= 71
    end

    test "a blank explicit expiry falls back to the preset", %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      view
      |> form("#grant-form", %{
        "grant" => %{"role" => "editor", "hours" => "168", "until" => ""}
      })
      |> render_submit()

      granted = reread(subject)
      assert DateTime.diff(granted.granted_role_expires_at, DateTime.utc_now(), :day) >= 6
    end

    # A stale or fat-fingered datetime is refused with a message rather than
    # silently becoming "no expiry", which `RoleGrant` would read as no grant.
    test "an expiry in the past is refused", %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")
      past = DateTime.utc_now() |> DateTime.add(-2, :day) |> Calendar.strftime("%Y-%m-%dT%H:%M")

      html =
        view
        |> form("#grant-form", %{
          "grant" => %{"role" => "editor", "hours" => "24", "until" => past}
        })
        |> render_submit()

      assert html =~ "Expires: must be in the future."
      assert is_nil(reread(subject).granted_role)
    end

    test "offers only tiers above the standing one", %{conn: conn} do
      admin = seeded(:admin)
      {:ok, _view, html} = live(conn, ~p"/editor/accounts/#{admin.id}")

      assert html =~ "already holds the highest role"
      refute html =~ "grant-form"
    end

    test "sends a password reset", %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      html = view |> element("button", "Send password reset") |> render_click()

      assert html =~ "Sent a reset link to"
    end

    test "signs the account out everywhere", %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      html = view |> element("button", "Sign out everywhere") |> render_click()

      assert html =~ "Signed out of every session"
    end

    test "says sign-out-everywhere also closes open editing rooms",
         %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert has_element?(
               view,
               "#sign-out-everywhere-hint",
               "also closes the collaborative-editing rooms this account has open"
             )
    end

    test "points a platform admin at signing out everyone on every site (#3487)",
         %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert has_element?(
               view,
               "#sign-out-everyone-on-every-site-hint",
               "sign out everyone on every site from the Sessions page"
             )

      assert has_element?(
               view,
               ~s{#sign-out-everyone-on-every-site-link[href="/editor/sessions#session-sign-out-everyone"]},
               "Open Sessions"
             )
    end

    test "a live temporary platform admin is pointed there too", %{subject: subject} do
      user =
        seeded(:editor, %{granted_role: :admin, granted_role_expires_at: in_hours(1)})

      {:ok, signed_in} =
        AshAuthentication.Strategy.action(
          AshAuthentication.Info.strategy!(User, :password),
          :sign_in,
          %{"email" => to_string(user.email), "password" => @password},
          []
        )

      conn = log_in(Phoenix.ConnTest.build_conn(), signed_in)
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert has_element?(view, "#sign-out-everyone-on-every-site-link")
    end

    test "no hint for an actor the sign-out would refuse", %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      # The same platform admin, as an API-key sign-in: the action refuses
      # it by name, so the page must not offer it.
      :sys.replace_state(view.pid, fn state ->
        update_in(state.socket, fn socket ->
          Phoenix.Component.assign(
            socket,
            :actor,
            Ash.Resource.set_metadata(socket.assigns.actor, %{using_api_key?: true})
          )
        end)
      end)

      render_patch(view, ~p"/editor/accounts/#{subject.id}")

      assert has_element?(view, "#sign-out-everywhere-hint")
      refute has_element?(view, "#sign-out-everyone-on-every-site-hint")
    end

    test "a site's admin who is not a platform admin never reaches it", %{subject: subject} do
      site_admin = authed_user(:viewer)
      member_of(site_admin, Accounts.default_org_id(), :admin)
      conn = log_in(Phoenix.ConnTest.build_conn(), site_admin)

      assert {:error, {_redirect, %{to: to}}} = live(conn, ~p"/editor/accounts/#{subject.id}")
      assert to =~ "/access-denied"
    end
  end

  # The audience checkboxes write the account's membership on the site the page
  # is served from — the value the read policy consults — and never the global
  # `User.audiences` column (#1646). Every "can it read" below is a real
  # `CMS.get_page` under the content read policy: the bug was a write that
  # stored fine and changed nothing.
  describe "audiences on this site" do
    setup %{conn: conn} do
      admin = authed_user(:admin)
      %{conn: log_in(conn, admin), admin: admin}
    end

    test "ticking an audience lets a member read gated content, unticking takes it away", %{
      conn: conn,
      admin: admin
    } do
      reader = seeded(:viewer)
      member_of(reader, Accounts.default_org_id())
      page = gated_page(admin, Accounts.default_org_id())

      refute can_read?(reader, page, Accounts.default_org_id())

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{reader.id}")

      html =
        view
        |> form("#audiences-form", %{"audiences" => %{"audience_#{@gated}" => "true"}})
        |> render_submit()

      assert flash_text(html) == "Audiences updated."
      assert checked_audiences(html) == [to_string(@gated)]
      assert can_read?(reader, page, Accounts.default_org_id())
      # The deprecated column is not what changed.
      assert reread(reader).audiences == []

      # Every box cleared, as the browser posts it: the shown twins and no box.
      shown =
        Map.new(KilnCMS.CMS.Audiences.all(), &{"shown_#{&1}", to_string(&1 == @gated)})

      render_hook(view, "save_audiences", %{"audiences" => Map.put(shown, "_submitted", "true")})

      assert membership_on(reader, Accounts.default_org_id()).audiences == []
      refute can_read?(reader, page, Accounts.default_org_id())
    end

    test "the global column no longer decides what a member sees ticked", %{conn: conn} do
      # What `--migrate-audiences` leaves behind: a membership, and a stale
      # global column the member's access no longer reads.
      reader = seeded(:viewer, %{audiences: [@gated]})
      member_of(reader, Accounts.default_org_id())

      {:ok, _view, html} = live(conn, ~p"/editor/accounts/#{reader.id}")

      assert checked_audiences(html) == []
    end

    test "an account with no membership gets one on the first save, keeping its tier", %{
      conn: conn,
      admin: admin
    } do
      editor = seeded(:editor, %{audiences: [@gated]})
      page = gated_page(admin, Accounts.default_org_id())

      {:ok, view, html} = live(conn, ~p"/editor/accounts/#{editor.id}")

      # Shown ticked from the fallback it reads through today, and said so.
      assert checked_audiences(html) == [to_string(@gated)]
      assert html =~ "belongs to no site yet"

      html = view |> form("#audiences-form") |> render_submit()

      assert flash_text(html) ==
               "Audiences updated. This account is now a member of #{Accounts.default_org().name}."

      membership = membership_on(editor, Accounts.default_org_id())
      assert membership.role == :editor
      assert membership.audiences == [@gated]
      assert Scoping.effective_tier(editor, Accounts.default_org_id()) == :editor
      assert can_read?(editor, page, Accounts.default_org_id())
      refute html =~ "belongs to no site yet"
    end

    @tag :console_host_declared
    test "an unchanged save on a member of other sites still adds it here as a viewer", %{
      conn: conn
    } do
      reader = seeded(:viewer)
      member_of(reader, seed_org().id, :editor)

      {:ok, view, html} = live(conn, ~p"/editor/accounts/#{reader.id}")

      assert checked_audiences(html) == []
      assert html =~ "belongs to other sites but not this one"

      html = view |> form("#audiences-form") |> render_submit()

      assert flash_text(html) ==
               "Audiences updated. This account is now a member of #{Accounts.default_org().name}."

      membership = membership_on(reader, Accounts.default_org_id())
      assert membership.role == :viewer
      assert membership.status == :active
      assert membership.audiences == []
    end

    @tag :console_host_declared
    test "edits the membership of the site being served, not another", %{conn: conn, admin: admin} do
      org = seed_org()
      reader = seeded(:viewer)
      member_of(reader, Accounts.default_org_id())
      member_of(reader, org.id)
      page = gated_page(admin, org.id)

      {:ok, view, html} =
        conn |> org_conn(org) |> live(~p"/editor/accounts/#{reader.id}")

      assert html =~ "Audiences on #{org.name}"

      view
      |> form("#audiences-form", %{"audiences" => %{"audience_#{@gated}" => "true"}})
      |> render_submit()

      assert membership_on(reader, org.id).audiences == [@gated]
      assert membership_on(reader, Accounts.default_org_id()).audiences == []
      assert can_read?(reader, page, org.id)
    end

    # #3394: a save writes only the boxes changed, so what another admin (or
    # billing, or an approval) wrote after this page rendered is kept.
    test "a stale page keeps an audience written since it rendered", %{conn: conn, admin: admin} do
      reader = seeded(:viewer)
      member_of(reader, Accounts.default_org_id())

      {:ok, view, html} = live(conn, ~p"/editor/accounts/#{reader.id}")
      assert checked_audiences(html) == []

      # A second admin ticks @gated after this page rendered.
      {:ok, _} =
        Accounts.change_membership_audiences(
          membership_on(reader, Accounts.default_org_id()),
          %{add: [@gated]},
          actor: admin
        )

      html = tick(view, :public)

      assert flash_text(html) == "Audiences updated."

      assert membership_on(reader, Accounts.default_org_id()).audiences ==
               Enum.sort([@gated, :public])

      assert Enum.sort(checked_audiences(html)) == Enum.sort([to_string(@gated), "public"])
    end

    test "a stale page does not put back an audience removed since it rendered", %{
      conn: conn,
      admin: admin
    } do
      reader = seeded(:viewer)
      row = member_of(reader, Accounts.default_org_id())
      {:ok, row} = Accounts.change_membership_audiences(row, %{add: [@gated]}, actor: admin)

      {:ok, view, html} = live(conn, ~p"/editor/accounts/#{reader.id}")
      assert checked_audiences(html) == [to_string(@gated)]

      {:ok, _} = Accounts.change_membership_audiences(row, %{remove: [@gated]}, actor: admin)

      tick(view, :public)

      assert membership_on(reader, Accounts.default_org_id()).audiences == [:public]
    end

    test "a payload without the shown boxes is refused as out of date", %{conn: conn} do
      reader = seeded(:viewer)
      member_of(reader, Accounts.default_org_id())

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{reader.id}")

      html =
        render_hook(view, "save_audiences", %{
          "audiences" => %{"_submitted" => "true", "audience_#{@gated}" => "true"}
        })

      assert html =~ "This page was out of date, so nothing was saved."
      assert membership_on(reader, Accounts.default_org_id()).audiences == []
    end

    test "an unchanged save writes nothing", %{conn: conn} do
      reader = seeded(:viewer)
      row = member_of(reader, Accounts.default_org_id())

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{reader.id}")
      html = save_unchanged(view)

      assert flash_text(html) == "No audiences changed."
      assert membership_on(reader, Accounts.default_org_id()).updated_at == row.updated_at
    end

    test "an editor of the site cannot reach the page" do
      editor = authed_user(:viewer)
      member_of(editor, Accounts.default_org_id(), :editor)

      conn = log_in(Phoenix.ConnTest.build_conn(), editor)

      assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
               live(conn, ~p"/editor/accounts")
    end

    test "an admin of another site cannot reach this site's page" do
      other_admin = authed_user(:viewer)
      member_of(other_admin, seed_org().id, :admin)

      conn = log_in(Phoenix.ConnTest.build_conn(), other_admin)

      assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
               live(conn, ~p"/editor/accounts")
    end
  end

  # A waiting or rejected registration keeps the audiences a platform admin sets
  # on its row and reads none of them until it is approved (#2251). The boxes
  # used to show what it reads now, which is nothing, so a second save, or a save
  # of the panel left as shown, wrote `[]` over the first (#2783).
  describe "a registration awaiting a decision" do
    setup %{conn: conn} do
      admin = authed_user(:admin)
      site_admin = seeded(:viewer)
      member_of(site_admin, Accounts.default_org_id(), :admin)
      %{conn: log_in(conn, admin), admin: admin, site_admin: site_admin}
    end

    test "a ticked audience stays ticked after the save and on a fresh visit", %{conn: conn} do
      {applicant, _row} = registration(:pending)

      {:ok, view, html} = live(conn, ~p"/editor/accounts/#{applicant.id}")
      assert checked_audiences(html) == []
      assert html =~ "has not been approved, so it reads nothing gated here yet"

      html = tick(view, @gated)

      assert flash_text(html) == "Audiences updated."
      assert checked_audiences(html) == [to_string(@gated)]
      assert membership_on(applicant, Accounts.default_org_id()).audiences == [@gated]

      {:ok, _view, html} = live(conn, ~p"/editor/accounts/#{applicant.id}")
      assert checked_audiences(html) == [to_string(@gated)]
    end

    test "audiences already stored on the registration show ticked", %{conn: conn} do
      {applicant, _row} = registration(:pending, [@gated])

      {:ok, _view, html} = live(conn, ~p"/editor/accounts/#{applicant.id}")

      assert checked_audiences(html) == [to_string(@gated)]
    end

    test "saving the panel unchanged keeps what is stored", %{conn: conn} do
      {applicant, _row} = registration(:pending, [@gated])

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{applicant.id}")
      html = save_unchanged(view)

      assert checked_audiences(html) == [to_string(@gated)]
      assert membership_on(applicant, Accounts.default_org_id()).audiences == [@gated]
    end

    test "ticking another audience adds it to what is stored", %{conn: conn} do
      {applicant, _row} = registration(:pending, [@gated])

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{applicant.id}")
      tick(view, :public)

      assert membership_on(applicant, Accounts.default_org_id()).audiences ==
               Enum.sort([@gated, :public])
    end

    test "the audiences survive later saves and apply once a site admin approves it", %{
      conn: conn,
      admin: admin,
      site_admin: site_admin
    } do
      {applicant, _row} = registration(:pending)
      page = gated_page(admin, Accounts.default_org_id())

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{applicant.id}")
      tick(view, @gated)
      view |> form("#access-form") |> render_submit()
      save_unchanged(view)

      row = membership_on(applicant, Accounts.default_org_id())
      assert row.audiences == [@gated]

      {:ok, approved} = Accounts.approve_registration(row, %{}, actor: site_admin)

      assert approved.audiences == [@gated]
      assert Scoping.audiences(reread(applicant), Accounts.default_org_id()) == [@gated]
      assert can_read?(applicant, page, Accounts.default_org_id())
    end

    test "storing audiences on a waiting registration grants nothing until approval", %{
      conn: conn,
      admin: admin,
      site_admin: site_admin
    } do
      {applicant, _row} = registration(:pending)
      page = gated_page(admin, Accounts.default_org_id())

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{applicant.id}")
      tick(view, @gated)

      assert Scoping.audiences(reread(applicant), Accounts.default_org_id()) == []
      refute can_read?(applicant, page, Accounts.default_org_id())

      row = membership_on(applicant, Accounts.default_org_id())
      {:ok, _approved} = Accounts.approve_registration(row, %{}, actor: site_admin)

      assert can_read?(applicant, page, Accounts.default_org_id())
    end

    test "a rejected registration keeps its audiences too, and they apply if it is approved", %{
      conn: conn,
      admin: admin,
      site_admin: site_admin
    } do
      {applicant, _row} = registration(:rejected)
      page = gated_page(admin, Accounts.default_org_id())

      {:ok, view, html} = live(conn, ~p"/editor/accounts/#{applicant.id}")
      assert html =~ "was rejected, so it reads nothing gated here"

      html = tick(view, @gated)
      assert checked_audiences(html) == [to_string(@gated)]

      html = save_unchanged(view)
      assert checked_audiences(html) == [to_string(@gated)]

      row = membership_on(applicant, Accounts.default_org_id())
      assert row.audiences == [@gated]
      refute can_read?(applicant, page, Accounts.default_org_id())

      {:ok, _approved} = Accounts.approve_registration(row, %{}, actor: site_admin)

      assert Scoping.audiences(reread(applicant), Accounts.default_org_id()) == [@gated]
      assert can_read?(applicant, page, Accounts.default_org_id())
    end
  end

  describe "removal" do
    setup %{conn: conn} do
      admin = authed_user(:admin)
      # A spare admin so the last-admin guard isn't what refuses the erasure.
      _spare = seeded(:admin)
      %{conn: log_in(conn, admin), subject: seeded(:editor)}
    end

    test "asks before erasing, then erases", %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      html = view |> element("button", "Delete account…") |> render_click()
      assert html =~ "Delete #{subject.email}?"
      assert html =~ "authored nothing"

      view |> element("#removal-confirm button", "Delete, keep content") |> render_click()

      erased = Accounts.get_user!(subject.id, authorize?: false)
      assert erased.anonymized_at
      assert to_string(erased.email) == "anonymized-#{subject.id}@deleted.invalid"
    end

    test "the confirmation can be dismissed", %{conn: conn, subject: subject} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      view |> element("button", "Delete account…") |> render_click()
      html = view |> element("button", "Cancel") |> render_click()

      refute html =~ "removal-confirm"
      assert is_nil(Accounts.get_user!(subject.id, authorize?: false).anonymized_at)
    end

    # #4018: the page names the step and the kind of error. The error's own
    # message quotes the row it failed on, here a payment provider's id.
    test "a failed erasure names its step and quotes no row", %{conn: conn, subject: subject} do
      marker = "marker-#{System.unique_integer([:positive])}"
      org_id = Accounts.default_org_id()

      tier =
        KilnCMS.Billing.create_tier!(
          %{
            name: "Removal tier",
            slug: "removal-#{marker}",
            audience: @gated,
            provider_price_id: "price_#{marker}"
          },
          authorize?: false,
          tenant: org_id
        )

      Ash.Seed.seed!(KilnCMS.Billing.Membership, %{
        org_id: org_id,
        user_id: subject.id,
        tier_id: tier.id,
        status: :active,
        provider_customer_id: marker
      })

      ShadowTable.shadow_refusing!("billing_memberships", "UPDATE", "provider_customer_id")
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      html = render_hook(view, "remove_account", %{"disposition" => "keep"})

      refute html =~ marker
      assert html =~ "wasn&#39;t erased: step cancel_memberships failed"
      assert html =~ "(rolled back (Ash.Error.Unknown.UnknownError))"
      assert html =~ "You can run the deletion again."
      refute html =~ "Any of its content"
      assert is_nil(reread(subject).anonymized_at)
    end

    # No step reports a foreign error any more, so the clause is asked directly.
    test "an error that isn't a refusal is named by its kind only" do
      error =
        "UPDATE refused for ada@private.example"
        |> RuntimeError.exception()
        |> Ash.Error.to_error_class()

      for {disposition, content} <- [
            {"keep", ""},
            {"archive", " Any of its content already archived stays archived."},
            {"trash", " Any of its content already moved to the trash stays there."}
          ] do
        assert KilnCMSWeb.AccountsLive.removal_error(error, disposition) ==
                 "The account wasn't erased (Ash.Error.Unknown.UnknownError). " <>
                   "You can run the deletion again." <> content
      end
    end

    test "the last admin is still refused in the guard's own words", %{conn: conn} do
      admin = authed_user(:admin)
      {:ok, view, _html} = conn |> log_in(admin) |> live(~p"/editor/accounts/#{admin.id}")

      for other <- Accounts.list_users!(authorize?: false),
          other.role == :admin and other.id != admin.id,
          do: Ash.Seed.update!(other, %{role: :viewer})

      html = render_hook(view, "remove_account", %{"disposition" => "keep"})

      assert html =~ "no admin"
      refute html =~ "wasn&#39;t erased"
    end

    test "an already-erased account offers no delete", %{conn: conn, subject: subject} do
      admin = seeded(:admin)
      {:ok, _} = Accounts.anonymize_user(subject, actor: admin)

      {:ok, _view, html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert html =~ "was erased on"
      refute html =~ "Delete account…"
    end
  end

  # The actions refuse every write that could give a tombstone access back, so
  # its page offers none of them (#3023, #3034).
  describe "an erased account" do
    setup %{conn: conn} do
      admin = authed_user(:admin)
      %{conn: log_in(conn, admin), admin: admin}
    end

    @erased_note "This account was erased. It can't be given a platform role, a temporary role or audiences."
    @erased_since "This account was erased after this page loaded, so nothing was changed."

    defp erase!(user, admin), do: Accounts.anonymize_user!(reread(user), actor: admin)

    defp assert_note_only(view) do
      assert has_element?(view, "#account-erased", @erased_note)

      for gone <- ["#access-form", "#site-audiences", "#temporary-role"] do
        refute has_element?(view, gone)
      end
    end

    test "shows one note instead of the three panels", %{conn: conn, admin: admin} do
      subject = seeded(:editor)
      member_of(subject, Accounts.default_org_id(), :editor)
      erase!(subject, admin)

      {:ok, view, html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert_note_only(view)
      for label <- ["Save access", "Save audiences", "Grant role"], do: refute(html =~ label)
      assert has_element?(view, ~s(button[phx-click="sign_out_everywhere"]))
    end

    test "a leftover temporary role has no button to end it", %{conn: conn, admin: admin} do
      subject = seeded(:viewer)
      erase!(subject, admin)

      Ash.Seed.update!(reread(subject), %{
        granted_role: :editor,
        granted_role_expires_at: in_hours(5)
      })

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert_note_only(view)
      refute has_element?(view, ~s(button[phx-click="revoke_grant"]))
    end

    test "with no memberships isn't said to use its platform role", %{conn: conn, admin: admin} do
      subject = seeded(:editor)
      erase!(subject, admin)

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert has_element?(
               view,
               "#sites-none",
               "No memberships. This account was erased, so it has no access to any site."
             )

      refute has_element?(view, "#sites-none", "uses its platform role")
    end

    test "a live account keeps the three panels and no note", %{conn: conn} do
      subject = seeded(:editor)
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      for shown <- ["#access-form", "#site-audiences", "#temporary-role"] do
        assert has_element?(view, shown)
      end

      refute has_element?(view, "#account-erased")
    end

    for {name, member?, attrs} <- [
          {"save_access", true, %{}},
          {"save_audiences", true, %{}},
          {"save_audiences without a membership here", false, %{}},
          {"grant_role", true, %{}},
          {"revoke_grant", true, %{granted_role: :admin}},
          {"approve_restore_hold", true, %{held: true}}
        ] do
      test "a page from before the erasure reloads on #{name}", %{conn: conn, admin: admin} do
        subject = stale_subject(unquote(Macro.escape(attrs)))
        if unquote(member?), do: member_of(subject, Accounts.default_org_id())

        {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")
        refute has_element?(view, "#account-erased")
        erase!(subject, admin)
        erased = reread(subject)

        push_stale(view, unquote(name))

        assert has_element?(view, "#flash-error", @erased_since)
        assert_note_only(view)

        now = reread(subject)

        assert {now.role, now.granted_role, now.hashed_password} ==
                 {erased.role, erased.granted_role, erased.hashed_password}

        assert Enum.all?(
                 Accounts.list_memberships_for_user!(subject.id, authorize?: false),
                 &(&1.audiences == [])
               )
      end
    end

    defp stale_subject(%{granted_role: role}),
      do: seeded(:viewer, %{granted_role: role, granted_role_expires_at: in_hours(5)})

    defp stale_subject(%{held: true}) do
      Ash.Seed.update!(seeded(:editor), %{
        hashed_password: KilnCMS.Accounts.RestoreHold.sentinel(~U[2026-12-01 09:30:15Z])
      })
    end

    defp stale_subject(_attrs), do: seeded(:viewer)

    defp push_stale(view, "save_access"),
      do: view |> form("#access-form", access: %{role: "editor"}) |> render_submit()

    defp push_stale(view, "save_audiences" <> _), do: tick(view, @gated)

    defp push_stale(view, "grant_role"),
      do: view |> form("#grant-form", grant: %{role: "editor"}) |> render_submit()

    defp push_stale(view, "approve_restore_hold"),
      do: view |> element("#approve-restore-hold") |> render_click()

    defp push_stale(view, "revoke_grant"),
      do: view |> element(~s(button[phx-click="revoke_grant"])) |> render_click()
  end

  # #2142: the role that applies now, once, up front; a live grant explained
  # under it; account status apart from the role.
  describe "role display" do
    setup %{conn: conn} do
      %{conn: log_in(conn, authed_user(:admin))}
    end

    defp badge_text(view, selector) do
      view
      |> element("#{selector}-tier")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.trim()
    end

    test "the register leads with the effective platform role and explains a live grant",
         %{conn: conn} do
      granted =
        seeded(:viewer, %{granted_role: :admin, granted_role_expires_at: in_hours(5)})

      {:ok, view, _html} = live(conn, ~p"/editor/accounts")
      row = "#account-#{granted.id}-role"

      assert badge_text(view, row) == "Admin"
      assert has_element?(view, row, "Platform:")

      line = view |> element("#{row}-grant") |> render()
      assert line =~ "Admin is temporary: until"
      assert line =~ "5 hours left"
      assert line =~ "then Viewer."
    end

    test "an expired grant shows the standing role alone", %{conn: conn} do
      expired =
        seeded(:viewer, %{granted_role: :admin, granted_role_expires_at: in_hours(-1)})

      {:ok, view, _html} = live(conn, ~p"/editor/accounts")
      row = "#account-#{expired.id}-role"

      assert badge_text(view, row) == "Viewer"
      refute has_element?(view, "#{row}-grant")
      refute has_element?(view, row, "temporary")
    end

    test "the account header shows the role, then status with what confirmation means",
         %{conn: conn} do
      subject =
        seeded(:editor, %{
          confirmed_at: nil,
          granted_role: :admin,
          granted_role_expires_at: in_hours(5)
        })

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert badge_text(view, "#account-role") == "Admin"
      assert has_element?(view, "#account-role-grant", "then Editor.")
      assert has_element?(view, "#account-status", "Email not confirmed")
      assert has_element?(view, "#account-status", "password sign-in")
      refute has_element?(view, "#account-role", "Email not confirmed")
    end

    test "a confirmed account carries no confirmation note", %{conn: conn} do
      subject = seeded(:viewer)
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      refute has_element?(view, "#account-status", "Email not confirmed")
      refute render(view) =~ "Single sign-on won"
    end

    test "the filters name what they filter", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor/accounts")

      assert has_element?(view, "#account-filters label", "Standing role")
      assert has_element?(view, "#account-filters option", "Any standing role")

      assert has_element?(
               view,
               ~s(#account-filters option[value="unconfirmed"]),
               "Email not confirmed"
             )

      assert has_element?(view, ~s(#account-filters option[value="viewer"]), "Viewer")

      # The standing-role filter says what it matches (#2364).
      assert has_element?(
               view,
               "#account-filters",
               "Matches the stored role; a temporary grant doesn't count."
             )
    end

    # A standing viewer with a live admin grant is listed under Viewer while
    # the badge reads Admin; the hint above is what explains that (#2364).
    test "the standing-role filter lists a granted viewer under Viewer", %{conn: conn} do
      granted =
        seeded(:viewer, %{granted_role: :admin, granted_role_expires_at: in_hours(5)})

      {:ok, view, _html} = live(conn, ~p"/editor/accounts")

      view
      |> form("#account-filters", %{"q" => to_string(granted.email), "role" => "viewer"})
      |> render_change()

      assert has_element?(view, "#account-#{granted.id}")
      assert badge_text(view, "#account-#{granted.id}-role") == "Admin"

      view
      |> form("#account-filters", %{"q" => to_string(granted.email), "role" => "admin"})
      |> render_change()

      refute has_element?(view, "#account-#{granted.id}")
    end

    test "the temporary role panel manages a live grant instead of restating it (#2364)",
         %{conn: conn} do
      subject = seeded(:viewer, %{granted_role: :editor, granted_role_expires_at: in_hours(5)})

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      # The header carries the sentence; the panel points at it and offers the
      # ways to change it.
      assert has_element?(view, "#account-role-grant", "Editor is temporary: until")
      assert has_element?(view, "#temporary-role-live", "To extend it or change the role")
      assert has_element?(view, "#temporary-role-live button", "End it now")
      refute has_element?(view, "#temporary-role-live", "Editor until")
      refute has_element?(view, "#temporary-role-live", "hours left")
    end

    test "an account with no memberships shows its default-site tier (#2364)", %{conn: conn} do
      subject = seeded(:editor)

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert has_element?(view, "#site-default-role", "On the default site:")
      assert badge_text(view, "#site-default-role") == "Editor"

      assert has_element?(
               view,
               "#sites-none",
               "No memberships: on the default site this account uses its platform role."
             )
    end

    test "a membership-less account's default-site line follows a live grant", %{conn: conn} do
      subject = seeded(:viewer, %{granted_role: :admin, granted_role_expires_at: in_hours(5)})

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert badge_text(view, "#site-default-role") == "Admin"
      assert has_element?(view, "#site-default-role-grant", "then Viewer.")
    end

    test "an account with memberships has no default-site line", %{conn: conn} do
      subject = seeded(:viewer)
      member_of(subject, Accounts.default_org_id())

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      refute has_element?(view, "#site-default-role")
    end

    test "a site row explains a live membership grant", %{conn: conn} do
      subject = seeded(:viewer)

      membership =
        member_of(subject, Accounts.default_org_id())
        |> Ash.Seed.update!(%{granted_role: :editor, granted_role_expires_at: in_hours(5)})

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")
      row = "#site-#{membership.id}-role"

      assert badge_text(view, row) == "Editor"
      assert has_element?(view, row, "On this site:")
      assert has_element?(view, "#{row}-grant", "Editor is temporary: until")
      assert has_element?(view, "#{row}-grant", "then Viewer.")
    end

    test "a platform admin's site row shows admin, overriding the site tier", %{conn: conn} do
      subject = seeded(:admin)
      membership = member_of(subject, Accounts.default_org_id(), :viewer)

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")
      row = "#site-#{membership.id}-role"

      assert badge_text(view, row) == "Admin"
      assert has_element?(view, row, "Site tier Viewer, overridden by the platform admin role.")
      refute has_element?(view, "#{row}-grant")
    end

    # The overridden tier is the one the membership grants now, grant included.
    test "the overridden site tier counts a live membership grant", %{conn: conn} do
      subject = seeded(:admin)

      membership =
        subject
        |> member_of(Accounts.default_org_id(), :viewer)
        |> Ash.Seed.update!(%{granted_role: :editor, granted_role_expires_at: in_hours(5)})

      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert has_element?(
               view,
               "#site-#{membership.id}-role",
               "Site tier Editor, overridden by the platform admin role."
             )
    end

    test "the confirmation note names only the single sign-on that refuses", %{conn: conn} do
      subject = seeded(:viewer, %{confirmed_at: nil})
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{subject.id}")

      assert has_element?(view, "#account-status", "A site's own single sign-on won't sign in")
    end
  end

  describe "accounts held after a restore" do
    setup %{conn: conn} do
      admin = authed_user(:admin)

      held =
        Ash.Seed.update!(seeded(:editor), %{
          hashed_password: KilnCMS.Accounts.RestoreHold.sentinel(~U[2026-12-01 09:30:15Z])
        })

      on_exit(fn -> KilnCMS.Accounts.AccountThrottle.reset(to_string(held.email)) end)
      %{conn: log_in(conn, admin), admin: admin, held: held}
    end

    test "the register says how many, filters to them, and badges each", %{
      conn: conn,
      held: held
    } do
      free = seeded(:editor)
      {:ok, view, html} = live(conn, ~p"/editor/accounts")

      assert html =~ "1 account is held after a database restore"

      html = view |> element("#restore-held-notice a", "Review them") |> render_click()

      assert html =~ to_string(held.email)
      refute html =~ to_string(free.email)
      assert html =~ "Held after restore"
      refute has_element?(view, "#restore-held-notice")
    end

    test "approving lifts the hold and says the link was emailed", %{conn: conn, held: held} do
      {:ok, view, html} = live(conn, ~p"/editor/accounts/#{held.id}")

      assert html =~ "Held since"
      assert has_element?(view, ~s(button[phx-click="send_password_reset"][disabled]))

      html = view |> element("#approve-restore-hold") |> render_click()

      assert html =~ "was emailed a link to set a new password"
      refute KilnCMS.Accounts.RestoreHold.held?(reread(held))
      refute has_element?(view, "#restore-hold")
    end

    test "a temporary admin is told only a standing admin can approve", %{held: held} do
      temp =
        seeded(:editor, %{
          granted_role: :admin,
          granted_role_expires_at: in_hours(1)
        })

      strategy = AshAuthentication.Info.strategy!(User, :password)

      {:ok, signed_in} =
        AshAuthentication.Strategy.action(
          strategy,
          :sign_in,
          %{"email" => to_string(temp.email), "password" => @password},
          []
        )

      {:ok, view, html} = live(log_in(build_conn(), signed_in), ~p"/editor/accounts/#{held.id}")

      assert html =~ "Only a standing platform admin can approve a held account."
      refute has_element?(view, "#approve-restore-hold")

      # A pushed event is re-checked, not trusted to the hidden button.
      assert render_hook(view, "approve_restore_hold", %{}) =~ "standing admin"
      assert KilnCMS.Accounts.RestoreHold.held?(reread(held))
    end

    test "a console sharing its origin with a site refuses the approval", %{
      conn: conn,
      held: held
    } do
      # Opened first: while the console shares its origin, a platform admin
      # reads no account's page at all. A site created since is refused at
      # the event.
      {:ok, view, _html} = live(conn, ~p"/editor/accounts/#{held.id}")
      seed_org()

      assert render_hook(view, "approve_restore_hold", %{}) =~ "KILN_CONSOLE_HOST"
      assert KilnCMS.Accounts.RestoreHold.held?(reread(held))
    end
  end
end
