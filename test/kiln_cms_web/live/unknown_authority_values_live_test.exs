defmodule KilnCMSWeb.UnknownAuthorityValuesLiveTest do
  @moduledoc """
  The console screens that show a role, a membership or a content record's
  state and audience, with a value a newer release wrote in the column (#3508,
  part D). Each renders, and no form writes over the value by default: a
  select with no option for it would show its first option as chosen, and the
  next save would write that (`public`, for an audience).
  """
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Types.UnknownAtom
  alias KilnCMSWeb.RoleDisplay

  @moduletag :capture_log
  @password "password123456"

  setup %{conn: conn} do
    admin = admin()

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    %{conn: conn, admin: admin, org_id: Accounts.default_org_id()}
  end

  defp admin do
    email = "uavl-#{uniq()}@example.com"
    user!(:admin, email)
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

  defp user!(role, email \\ nil) do
    Ash.Seed.seed!(User, %{
      email: email || "uavl-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp uniq, do: System.unique_integer([:positive])
  defp unknown, do: NewerReleaseRows.unknown()
  defp set!(row, table, column), do: NewerReleaseRows.triggered_column!(table, row.id, column)
  defp stored(table, row, column), do: NewerReleaseRows.stored_row(table, row.id)[column]

  describe "Team" do
    setup ctx do
      user = user!(:viewer)

      membership =
        Ash.Seed.seed!(OrgMembership, %{
          user_id: user.id,
          organization_id: ctx.org_id,
          role: :editor
        })

      set!(membership, "org_memberships", "role")
      %{member: user, membership: membership}
    end

    test "lists a member whose tier is unknown as having no access", ctx do
      {:ok, lv, html} = live(ctx.conn, ~p"/editor/team")
      assert html =~ to_string(ctx.member.email)
      assert has_element?(lv, "#member-#{ctx.membership.id}", "No access")
    end

    test "the edit form offers the stored tier, selected, and saving keeps it", ctx do
      {:ok, lv, _html} = live(ctx.conn, ~p"/editor/team")

      lv
      |> element(~s([phx-click="edit_member"][phx-value-id="#{ctx.membership.id}"]))
      |> render_click()

      form = "#edit-member-#{ctx.membership.id}"
      assert has_element?(lv, ~s(#{form} option[value="#{unknown()}"][selected]))

      refute render(lv) =~ "already holds the highest tier"
      assert render(lv) =~ "Choose a tier before granting a temporary one."

      lv |> form(form) |> render_change()
      assert has_element?(lv, ~s(#{form} option[value="#{unknown()}"][selected]))
      # A refused save would leave the column as it was, too.
      assert lv |> form(form) |> render_submit() =~ "Saved."

      assert stored("org_memberships", ctx.membership, "role") == unknown()
    end

    test "choosing a tier replaces it", ctx do
      {:ok, lv, _html} = live(ctx.conn, ~p"/editor/team")

      lv
      |> element(~s([phx-click="edit_member"][phx-value-id="#{ctx.membership.id}"]))
      |> render_click()

      lv
      |> form("#edit-member-#{ctx.membership.id}", member: %{role: "viewer"})
      |> render_submit()

      assert stored("org_memberships", ctx.membership, "role") == "viewer"
    end

    # On neither roster: it is not a seat, and not a registration to decide.
    test "a membership in an unknown status is on neither Team nor Registrations", ctx do
      set!(ctx.membership, "org_memberships", "status")

      for path <- [~p"/editor/team", ~p"/editor/registrations"] do
        assert {:ok, _lv, html} = live(ctx.conn, path)
        refute html =~ to_string(ctx.member.email)
      end
    end

    # The tier an invitation offers is nobody's access yet, so its text is
    # shown (#4084). It is the only role label that shows one.
    test "an invitation to an unknown tier shows the stored text on both pages", ctx do
      invitation =
        Accounts.invite_to_org!(
          %{organization_id: ctx.org_id, email: "uavl-i-#{uniq()}@example.com", role: :editor},
          actor: ctx.admin
        )

      set!(invitation, "invitations", "role")

      {:ok, team, _html} = live(ctx.conn, ~p"/editor/team")
      assert has_element?(team, "#invitation-#{invitation.id}", unknown())
      refute has_element?(team, "#invitation-#{invitation.id}", "No access")

      {:ok, registrations, _html} = live(ctx.conn, ~p"/editor/registrations")
      row = "#registrations-invitation-#{invitation.id}"
      assert has_element?(registrations, row, unknown())
      refute has_element?(registrations, row, "No access")
    end
  end

  describe "a membership in an unknown status" do
    setup ctx do
      user = user!(:viewer)

      membership =
        Ash.Seed.seed!(OrgMembership, %{
          user_id: user.id,
          organization_id: ctx.org_id,
          role: :editor,
          audiences: [:member]
        })

      set!(membership, "org_memberships", "status")
      %{member: user, membership: membership}
    end

    test "reads as no access, with the stored text, on the account's page", ctx do
      {:ok, lv, _html} = live(ctx.conn, ~p"/editor/accounts/#{ctx.member.id}")

      tier = "#site-#{ctx.membership.id}-role-tier"
      assert has_element?(lv, tier, "No access (#{unknown()})")
      refute has_element?(lv, tier, "Editor")

      assert has_element?(lv, "#audiences-source", unknown())
      refute has_element?(lv, "#audiences-source", "has not been approved")
      # What the row stores is still what a save edits.
      assert has_element?(lv, ~s(input[name="audiences[audience_member]"][checked]))
    end

    # The row says editor, and gives nothing.
    test "is not described by the tier its row holds, under a platform role either", ctx do
      Ash.Seed.update!(ctx.member, %{role: :admin})
      {:ok, lv, _html} = live(ctx.conn, ~p"/editor/accounts/#{ctx.member.id}")

      summary = "#site-#{ctx.membership.id}-role"
      assert has_element?(lv, summary, "Site tier No access (#{unknown()})")
      refute has_element?(lv, summary, "Site tier Editor")
    end

    test "names nothing it gives in the person's own settings", ctx do
      access = RoleDisplay.site_access(ctx.member, ctx.org_id)

      assert access.tier == :none
      assert RoleDisplay.access_label(access) == "No access (#{unknown()})"
      assert RoleDisplay.grant_text(access) == nil
    end
  end

  describe "a role this release does not know, in a label" do
    test "is no access wherever somebody holds it, and its text only on an invitation" do
      role = %UnknownAtom{value: unknown()}

      assert RoleDisplay.role_label(role) == "No access"
      assert RoleDisplay.invited_role_label(role) == "#{unknown()} (not known to this release)"

      for tier <- [:admin, :editor, :viewer] do
        assert RoleDisplay.invited_role_label(tier) == RoleDisplay.role_label(tier)
      end
    end

    test "is what a temporary role returns to: no access, and the console closes" do
      ends = DateTime.add(DateTime.utc_now(), 2, :hour)

      user = %{
        user!(:viewer)
        | role: %UnknownAtom{value: unknown()},
          granted_role: :admin,
          granted_role_expires_at: ends
      }

      access = RoleDisplay.platform_access(user)
      assert access.tier == :admin
      assert access.changes == [{ends, :none}]
      assert RoleDisplay.grant_text(access) =~ "then No access."
      assert RoleDisplay.console_access_ends_at(access) == ends

      # A temporary role this release doesn't know raises nothing, and is not named.
      held = %{user | role: :editor, granted_role: %UnknownAtom{value: unknown()}}
      access = RoleDisplay.platform_access(held)
      assert access.tier == :editor
      assert RoleDisplay.grant_text(access) == nil
      assert RoleDisplay.access_label(access) == "Editor"
    end
  end

  describe "Accounts" do
    setup do
      user = user!(:editor)
      set!(user, "users", "role")
      %{account: user}
    end

    test "lists the account, and its page offers the stored role, selected", ctx do
      assert {:ok, _lv, _html} = live(ctx.conn, ~p"/editor/accounts")

      {:ok, lv, _html} = live(ctx.conn, ~p"/editor/accounts/#{ctx.account.id}")
      assert has_element?(lv, ~s(#access-form option[value="#{unknown()}"][selected]))

      panel = "#temporary-role-nothing-to-grant"
      assert has_element?(lv, panel, "Choose a role for it")
      refute has_element?(lv, panel, "highest role")
    end

    test "saving it unchanged is refused; choosing a role replaces it", ctx do
      {:ok, lv, _html} = live(ctx.conn, ~p"/editor/accounts/#{ctx.account.id}")

      lv |> form("#access-form") |> render_submit()
      assert stored("users", ctx.account, "role") == unknown()

      lv |> form("#access-form", access: %{role: "viewer"}) |> render_submit()
      assert stored("users", ctx.account, "role") == "viewer"
    end
  end

  describe "an account whose own role is unknown" do
    test "is not let into the console" do
      user = admin()
      set!(user, "users", "role")

      conn =
        build_conn()
        |> Phoenix.ConnTest.init_test_session(%{})
        |> AshAuthentication.Plug.Helpers.store_in_session(user)

      assert {:error, {:redirect, _to}} = live(conn, ~p"/editor")
    end
  end

  describe "content" do
    setup ctx do
      page = CMS.create_page!(%{title: "Held", slug: "uavl-#{uniq()}"}, actor: ctx.admin)
      %{page: CMS.publish_page!(page, %{}, actor: ctx.admin)}
    end

    test "the list, the editor, SEO and Translations render a record in an unknown state",
         ctx do
      set!(ctx.page, "pages", "state")

      assert {:ok, _lv, html} = live(ctx.conn, ~p"/editor")
      assert html =~ unknown()
      assert {:ok, _lv, _html} = live(ctx.conn, ~p"/editor/content/page/#{ctx.page.id}")
      assert {:ok, _lv, html} = live(ctx.conn, ~p"/editor/seo")
      assert html =~ unknown()
      assert {:ok, _lv, _html} = live(ctx.conn, ~p"/editor/translations")
    end

    test "the public site does not serve a record in an unknown state or audience", ctx do
      # Not fetched first: a rendered page is cached, and this test writes
      # the column behind the cache's back.
      set!(ctx.page, "pages", "audience")
      assert build_conn() |> get("/#{ctx.page.slug}") |> Map.fetch!(:status) == 404

      other = CMS.create_page!(%{title: "Other", slug: "uavl-#{uniq()}"}, actor: ctx.admin)
      other = CMS.publish_page!(other, %{}, actor: ctx.admin)
      set!(other, "pages", "state")
      assert build_conn() |> get("/#{other.slug}") |> Map.fetch!(:status) == 404
    end

    # Without the stored value among the options the browser shows `public`
    # as chosen, and a save would publish a gated record to everyone.
    test "the editor offers the stored audience, selected, and a save keeps it", ctx do
      set!(ctx.page, "pages", "audience")

      {:ok, lv, _html} = live(ctx.conn, ~p"/editor/content/page/#{ctx.page.id}")
      assert has_element?(lv, ~s(#page-editor option[value="#{unknown()}"][selected]))

      lv |> form("#page-editor", form: %{seo_description: "Kept"}) |> render_change()
      assert has_element?(lv, ~s(#page-editor option[value="#{unknown()}"][selected]))
      # A refused save would leave the column as it was, too. The record is
      # live, so the edit lands in its working copy.
      assert lv |> form("#page-editor", form: %{seo_description: "Kept"}) |> render_submit() =~
               "Saved."

      assert stored("pages", ctx.page, "audience") == unknown()
    end

    test "choosing an audience in the editor replaces it", ctx do
      set!(ctx.page, "pages", "audience")

      {:ok, lv, _html} = live(ctx.conn, ~p"/editor/content/page/#{ctx.page.id}")
      lv |> form("#page-editor", form: %{audience: "member"}) |> render_submit()

      assert stored("pages", ctx.page, "audience") == "member"
    end
  end
end
