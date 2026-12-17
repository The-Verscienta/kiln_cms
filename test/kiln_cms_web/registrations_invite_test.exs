defmodule KilnCMSWeb.RegistrationsInviteTest do
  @moduledoc """
  "Invite someone" on `/editor/registrations` (#2451): a standing site admin
  invites to their own site at editor or viewer tier, and resends or revokes
  the site's invitations below admin. A temporary site admin sees no panel and
  a pushed event of theirs sends nothing. The domain rules are
  `KilnCMS.Accounts.SiteAdminInvitationTest`.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User

  @moduletag :capture_log

  @password "registrations-invite-123"

  defp uniq, do: System.unique_integer([:positive])
  defp address, do: "reginv-#{uniq()}@example.com"

  defp seed_user(attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: address(),
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: :viewer
        },
        attrs
      )
    )
  end

  defp log_in(conn, user) do
    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => to_string(user.email), "password" => @password},
        []
      )

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp member!(org, role, attrs \\ %{}) do
    user = seed_user()

    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{organization_id: org.id, user_id: user.id, role: role}, attrs)
    )

    user
  end

  defp seed_invitation(org, attrs) do
    Ash.Seed.seed!(
      Invitation,
      Map.merge(
        %{
          organization_id: org.id,
          email: address(),
          role: :editor,
          token_hash: Invitations.hash(Invitations.generate_token()),
          expires_at: Invitations.expiry(),
          last_sent_at: DateTime.utc_now(),
          sent_count: 1
        },
        attrs
      )
    )
  end

  defp invitations(org) do
    # authorize?: false — the test's own read-back of the site's rows.
    Accounts.list_invitations!(authorize?: false, query: [filter: [organization_id: org.id]])
  end

  defp open(conn, site, user) do
    {:ok, lv, html} = conn |> org_conn(site) |> log_in(user) |> live(~p"/editor/registrations")
    {lv, html}
  end

  setup do
    site = org("reginv")
    %{site: site, admin: member!(site, :admin)}
  end

  test "a site admin invites someone as an editor, and the row lists them", ctx do
    {lv, html} = open(ctx.conn, ctx.site, ctx.admin)
    assert html =~ "Invite someone"
    assert has_element?(lv, "#registrations-invitations-empty")

    email = address()

    html =
      lv
      |> form("#registrations-invite-form", invite: %{email: email, role: "editor"})
      |> render_submit()

    assert html =~ "Invitation sent to #{email}"
    assert [%Invitation{role: :editor, invited_by_id: invited_by} = row] = invitations(ctx.site)
    assert invited_by == ctx.admin.id
    assert has_element?(lv, "#registrations-invitation-#{row.id}", email)
    assert has_element?(lv, "#registrations-resend-#{row.id}")
    assert has_element?(lv, "#registrations-revoke-#{row.id}")
  end

  @tag :console_host_declared
  test "a platform admin adding a legacy editor as a viewer is told the tier was kept (#3178)",
       ctx do
    platform_admin = seed_user(%{role: :admin})
    legacy = seed_user(%{role: :editor})
    {lv, _html} = open(ctx.conn, Accounts.default_org(), platform_admin)

    html =
      lv
      |> form("#registrations-invite-form",
        invite: %{email: to_string(legacy.email), role: "viewer"}
      )
      |> render_submit()

    assert html =~
             "They were already an editor here, above the tier you picked; nothing was lowered. Use Edit on Team to change it."

    assert Accounts.get_org_membership!(legacy.id, Accounts.default_org_id(), authorize?: false).role ==
             :editor
  end

  test "a crafted tier is sent as viewer, never admin", ctx do
    {lv, _html} = open(ctx.conn, ctx.site, ctx.admin)

    render_submit(lv, "invite", %{"invite" => %{"email" => address(), "role" => "admin"}})

    assert [%Invitation{role: :viewer}] = invitations(ctx.site)
  end

  test "revoke and resend work on rows below admin, and an admin row offers neither", ctx do
    editor_row = seed_invitation(ctx.site, %{role: :editor})
    admin_row = seed_invitation(ctx.site, %{role: :admin})
    {lv, _html} = open(ctx.conn, ctx.site, ctx.admin)

    refute has_element?(lv, "#registrations-resend-#{admin_row.id}")
    refute has_element?(lv, "#registrations-revoke-#{admin_row.id}")

    # Pushed anyway: the action refuses, and the row stands.
    html = render_click(lv, "revoke_invitation", %{"id" => admin_row.id})
    assert html =~ "Couldn&#39;t revoke that invitation."
    render_click(lv, "resend_invitation", %{"id" => admin_row.id})
    assert Enum.any?(invitations(ctx.site), &(&1.token_hash == admin_row.token_hash))

    lv |> element("#registrations-resend-#{editor_row.id}") |> render_click()
    refute Enum.any?(invitations(ctx.site), &(&1.token_hash == editor_row.token_hash))

    html = lv |> element("#registrations-revoke-#{editor_row.id}") |> render_click()
    assert html =~ "Invitation revoked."
    assert Enum.map(invitations(ctx.site), & &1.id) == [admin_row.id]
  end

  test "a suppressed address gets the generic refusal", ctx do
    email = address()
    Ash.Seed.seed!(KilnCMS.Mail.SuppressedRecipient, %{email: email})
    {lv, _html} = open(ctx.conn, ctx.site, ctx.admin)

    html =
      lv
      |> form("#registrations-invite-form", invite: %{email: email, role: "viewer"})
      |> render_submit()

    assert html =~ "Couldn&#39;t send an invitation to that address."
    refute html =~ "suppression"
    assert invitations(ctx.site) == []
  end

  test "a temporary site admin sees no invite panel, and a pushed invite sends nothing", ctx do
    temporary =
      member!(ctx.site, :editor, %{
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      })

    {lv, html} = open(ctx.conn, ctx.site, temporary)
    refute html =~ "Invite someone"
    refute has_element?(lv, "#registrations-invite-form")

    render_submit(lv, "invite", %{"invite" => %{"email" => address(), "role" => "viewer"}})
    assert invitations(ctx.site) == []
  end
end

defmodule KilnCMSWeb.RegistrationsInviteBudgetTest do
  @moduledoc """
  What "Invite someone" says when an address's invitation budget is spent:
  a site admin's sends spend their own site's share, so one site's sending
  never refuses another's, and a full ceiling across sites reads as the
  generic refusal. The domain rules are `KilnCMS.Accounts.InvitationBudgetTest`.

  `async: false`: it narrows `KilnCMS.Accounts.AccountThrottle`'s mail budgets
  with `Application.put_env`, which every concurrent test would see.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User

  @moduletag :capture_log

  @password "registrations-invite-123"

  # Each site's share of an address is 2, the ceiling across sites 4, and the
  # platform admins' share 2.
  setup do
    original = Application.get_env(:kiln_cms, AccountThrottle, [])

    Application.put_env(
      :kiln_cms,
      AccountThrottle,
      Keyword.merge(original,
        mail_budget: 2,
        invitation_site_mail_budget: 2,
        invitation_tenant_ceiling: 4
      )
    )

    on_exit(fn -> Application.put_env(:kiln_cms, AccountThrottle, original) end)
    KilnCMS.ChallengeFixtures.pin_windows!([:mail])
  end

  defp uniq, do: System.unique_integer([:positive])

  defp seed_user(role \\ :viewer) do
    Ash.Seed.seed!(User, %{
      email: "reginv-budget-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp site_admin(site) do
    user = seed_user()
    Ash.Seed.seed!(OrgMembership, %{organization_id: site.id, user_id: user.id, role: :admin})
    user
  end

  defp address(site_ids) do
    email = "reginv-budget-to-#{uniq()}@example.com"

    on_exit(fn ->
      AccountThrottle.reset(email)
      Enum.each(site_ids, &AccountThrottle.forget_site_invitation(&1, email))
    end)

    email
  end

  defp open(conn, site, user) do
    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => to_string(user.email), "password" => @password},
        []
      )

    {:ok, lv, _html} =
      conn
      |> org_conn(site)
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(user)
      |> live(~p"/editor/registrations")

    lv
  end

  defp submit_invite(lv, email) do
    lv
    |> form("#registrations-invite-form", invite: %{email: email, role: "viewer"})
    |> render_submit()
  end

  # Two sends to `email` from `site`: its whole share.
  defp spend_share!(site, email) do
    admin = site_admin(site)

    invitation =
      Accounts.invite_to_org!(%{organization_id: site.id, email: email, role: :viewer},
        actor: admin,
        tenant: site
      )

    Accounts.resend_invitation!(invitation, %{}, actor: admin, tenant: site)
  end

  test "another site's spent share doesn't stop this site, and this site's own is named",
       %{conn: conn} do
    [a, b] = [org("reginv-ba"), org("reginv-bb")]
    email = address([a.id, b.id])
    resent = spend_share!(a, email)

    lv_b = open(conn, b, site_admin(b))
    assert submit_invite(lv_b, email) =~ "Invitation sent to #{email}"

    lv_a = open(conn, a, site_admin(a))
    html = lv_a |> element("#registrations-resend-#{resent.id}") |> render_click()
    assert html =~ "This site has sent that address too many invitations in the last hour."
    refute html =~ "That address has been sent too many invitations"
  end

  test "over the ceiling across sites, a resend gets the generic refusal", %{conn: conn} do
    [a, b, c] = [org("reginv-ca"), org("reginv-cb"), org("reginv-cc")]
    email = address([a.id, b.id, c.id])
    spend_share!(a, email)
    spend_share!(b, email)

    lv = open(conn, c, site_admin(c))
    # This site's first send of the window goes, whatever the ceiling.
    assert submit_invite(lv, email) =~ "Invitation sent to #{email}"

    [row] =
      Accounts.list_invitations!(
        authorize?: false,
        query: [filter: [organization_id: c.id]]
      )

    # Every resend meets the ceiling: this site has sent one, not its share.
    for _ <- 1..3 do
      html = lv |> element("#registrations-resend-#{row.id}") |> render_click()
      assert html =~ "Couldn&#39;t send an invitation to that address."
      refute html =~ "too many invitations"
    end
  end

  @tag :console_host_declared
  test "a platform admin over the platform admins' share is told so by name", %{conn: conn} do
    default = Accounts.default_org()
    email = address([default.id])

    assert AccountThrottle.allow_mail?(:invitation, email)
    assert AccountThrottle.allow_mail?(:invitation, email)

    lv = open(conn, default, seed_user(:admin))

    assert submit_invite(lv, email) =~
             "That address has been sent too many invitations in the last hour. Try again later."
  end
end
