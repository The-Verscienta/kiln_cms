defmodule KilnCMSWeb.RegistrationApprovalTest do
  @moduledoc """
  Registration approval (#2251) through the web: the queue page, the console
  gate and the headless sign-in against an approved twin, the `/account`
  notice, the Team page's pointer, and the register form on a tenant host.

  The domain rules — who may decide, the races, the setting failing closed —
  are `KilnCMS.Accounts.RegistrationApprovalTest`.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @moduletag :capture_log

  @password "registration-web-123"

  defp uniq, do: System.unique_integer([:positive])

  defp seed_user(role \\ :viewer, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "regweb-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp signed_in(user) do
    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => to_string(user.email), "password" => @password},
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(signed_in(user))
  end

  defp row(user, org_id, role, status) do
    Ash.Seed.seed!(OrgMembership, %{
      user_id: user.id,
      organization_id: org_id,
      role: role,
      status: status
    })
  end

  defp site_admin(org) do
    admin = seed_user()
    row(admin, org.id, :admin, :active)
    admin
  end

  defp status_of(user, org),
    do: Accounts.get_org_membership!(user.id, org.id, authorize?: false).status

  # A registration on `org` the site's expiry turned away (#2515); its
  # applicant stays unconfirmed unless `confirmed?: true` (confirmed since,
  # by a route that does not re-queue it).
  defp expired_row(org, opts \\ []) do
    applicant = seed_user(:viewer, %{confirmed_at: nil})
    pending = row(applicant, org.id, :viewer, :pending)

    expired =
      Accounts.expire_registration!(pending, actor: KilnCMS.Accounts.Registrations.system())

    if Keyword.get(opts, :confirmed?, false),
      do: Ash.Seed.update!(applicant, %{confirmed_at: DateTime.utc_now()})

    expired
  end

  defp applicant_of(membership), do: Accounts.get_user!(membership.user_id, authorize?: false)

  describe "the queue page" do
    setup do
      site = org("regqueue")
      applicant = seed_user()
      row(applicant, site.id, :viewer, :pending)
      unconfirmed = seed_user(:viewer, %{confirmed_at: nil})
      row(unconfirmed, site.id, :viewer, :pending)
      %{site: site, applicant: applicant, unconfirmed: unconfirmed}
    end

    test "a site admin approves a confirmed applicant", %{conn: conn} = ctx do
      {:ok, lv, html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations")

      assert html =~ to_string(ctx.applicant.email)
      membership = Accounts.get_org_membership!(ctx.applicant.id, ctx.site.id, authorize?: false)

      html = lv |> element("#approve-#{membership.id}") |> render_click()

      assert html =~ "Approved #{ctx.applicant.email}"
      assert status_of(ctx.applicant, ctx.site) == :active
      refute has_element?(lv, "#registration-#{membership.id}")
    end

    test "the page says who is told, and a standing admin is offered the decisions",
         %{conn: conn} = ctx do
      {:ok, lv, html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations")

      assert has_element?(lv, "#registrations-notice-help", "Opening this page marks yours read.")
      assert html =~ "emailed your decision"
      refute has_element?(lv, "#registrations-read-only")
    end

    # A temporary platform admin passes the admin bypass, so the policy alone
    # would offer the buttons; `StandingAdminOnly` then refuses the action.
    @tag :console_host_declared
    test "a temporary platform admin is not offered the decisions", %{conn: conn} = ctx do
      temporary =
        seed_user(:viewer, %{
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        })

      {:ok, lv, html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(temporary)
        |> live(~p"/editor/registrations")

      membership = Accounts.get_org_membership!(ctx.applicant.id, ctx.site.id, authorize?: false)
      assert html =~ to_string(ctx.applicant.email)
      assert has_element?(lv, "#registrations-read-only")
      refute has_element?(lv, "#approve-#{membership.id}")
      refute has_element?(lv, "#reject-#{membership.id}")
    end

    # Without a console host a standing platform admin's power is withheld
    # here: they are told that, not that their role is temporary.
    test "a platform admin refused by the shared origin is told why", %{conn: conn} = ctx do
      {:ok, lv, _html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(seed_user(:admin))
        |> live(~p"/editor/registrations")

      assert has_element?(lv, "#console-origin-notice")
      refute has_element?(lv, "#registrations-read-only")
    end

    # #2515 C4: the erasure guard's refusal is not a permission problem.
    test "an erasure refused by its guard is not reported as a missing permission" do
      error =
        Ash.Error.to_error_class(KilnCMS.Accounts.Errors.ErasureRefused.exception([]))

      message = KilnCMSWeb.RegistrationsLive.error_message(error)
      assert message =~ "couldn't be erased"
      refute message =~ "permission"

      assert KilnCMSWeb.RegistrationsLive.error_message(%Ash.Error.Forbidden{errors: []}) =~
               "permission"
    end

    # #4018: a site admin is told the outcome, not the step or its error.
    test "a failed erasure says the account couldn't be erased, and nothing technical" do
      error =
        Ash.Error.to_error_class(
          KilnCMS.Accounts.Errors.ErasureFailed.exception(
            step: :cancel_memberships,
            error: "Postgrex.Error: check_violation"
          )
        )

      message = KilnCMSWeb.RegistrationsLive.error_message(error)
      assert message =~ "couldn't be erased, so nothing was changed"
      refute message =~ "cancel_memberships"
      refute message =~ "Postgrex"
    end

    # #3396: audiences set on the waiting row (#2783) go live on approval, so
    # the row and the confirmation say so.
    test "a row's pre-set audiences show on it and in the approval", %{conn: conn} = ctx do
      membership =
        ctx.applicant.id
        |> Accounts.get_org_membership!(ctx.site.id, authorize?: false)
        |> Ash.Seed.update!(%{audiences: [:member]})

      unconfirmed =
        Accounts.get_org_membership!(ctx.unconfirmed.id, ctx.site.id, authorize?: false)

      {:ok, lv, _html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations")

      assert has_element?(
               lv,
               "#registration-audiences-#{membership.id}",
               "Approving also grants: member"
             )

      refute has_element?(lv, "#registration-audiences-#{unconfirmed.id}")

      html = lv |> element("#approve-#{membership.id}") |> render_click()

      assert html =~
               "They can now read this site as a viewer, with these audiences: member."

      assert Accounts.get_org_membership!(ctx.applicant.id, ctx.site.id, authorize?: false).audiences ==
               [:member]
    end

    test "an unconfirmed applicant offers Reject only, and rejecting keeps the account",
         %{conn: conn} = ctx do
      {:ok, lv, _html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations")

      membership =
        Accounts.get_org_membership!(ctx.unconfirmed.id, ctx.site.id, authorize?: false)

      assert has_element?(lv, "#registrations-unconfirmed #reject-#{membership.id}")
      refute has_element?(lv, "#approve-#{membership.id}")

      # A pushed approve for it (no button) is refused by the action.
      render_click(lv, "approve", %{"id" => membership.id})
      assert status_of(ctx.unconfirmed, ctx.site) == :pending

      lv |> element("#reject-#{membership.id}") |> render_click()
      assert status_of(ctx.unconfirmed, ctx.site) == :rejected
      assert {:ok, %User{}} = Accounts.get_user(ctx.unconfirmed.id, authorize?: false)

      {:ok, rejected, _html} =
        live(
          log_in(build_conn() |> org_conn(ctx.site), site_admin(ctx.site)),
          ~p"/editor/registrations?status=rejected"
        )

      assert has_element?(rejected, "#registrations-rejected #registration-#{membership.id}")
    end

    test "the Rejected tab can reverse a rejection of a confirmed address", %{conn: conn} = ctx do
      membership = Accounts.get_org_membership!(ctx.applicant.id, ctx.site.id, authorize?: false)
      Accounts.reject_registration!(membership, %{}, authorize?: false)

      {:ok, lv, _html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations?status=rejected")

      refute has_element?(lv, "#reject-#{membership.id}")
      lv |> element("#approve-#{membership.id}") |> render_click()
      assert status_of(ctx.applicant, ctx.site) == :active
    end

    test "a long queue is paged with Load more, and a decision keeps the loaded rows",
         %{conn: conn} = ctx do
      page_size = KilnCMS.Accounts.Registrations.page_size()
      for _ <- 1..page_size, do: row(seed_user(), ctx.site.id, :viewer, :pending)

      {:ok, lv, _html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations")

      confirmed = fn ->
        lv
        |> render()
        |> Floki.parse_document!()
        |> Floki.find("#registrations-confirmed li[id^=registration-]")
        |> length()
      end

      # The heading counts what is waiting (setup's one plus the page), not
      # what is loaded.
      assert render(lv) =~ "Waiting for approval (#{page_size + 1})"
      assert confirmed.() == page_size

      lv |> element("#registrations-load-more-confirmed") |> render_click()
      assert confirmed.() == page_size + 1
      refute has_element?(lv, "#registrations-load-more-confirmed")

      # Deciding one takes only that row out: the second page stays loaded.
      membership = Accounts.get_org_membership!(ctx.applicant.id, ctx.site.id, authorize?: false)
      lv |> element("#approve-#{membership.id}") |> render_click()
      assert confirmed.() == page_size
      assert render(lv) =~ "Waiting for approval (#{page_size})"
    end

    test "a wave of unconfirmed sign-ups does not hide a confirmed applicant", %{conn: conn} do
      site = org("regqueue-bots")

      for _ <- 1..60,
          do: row(seed_user(:viewer, %{confirmed_at: nil}), site.id, :viewer, :pending)

      real = seed_user()
      row(real, site.id, :viewer, :pending)
      membership = Accounts.get_org_membership!(real.id, site.id, authorize?: false)

      {:ok, lv, _html} =
        conn |> org_conn(site) |> log_in(site_admin(site)) |> live(~p"/editor/registrations")

      assert has_element?(lv, "#registrations-confirmed #approve-#{membership.id}")
      refute has_element?(lv, "#registrations-empty")
      assert has_element?(lv, "#registrations-load-more-unconfirmed")
      assert render(lv) =~ "Email not confirmed yet (60)"
    end

    test "an id from another site's queue decides nothing", %{conn: conn} = ctx do
      other = org("regqueue-other")
      foreign = seed_user()
      row(foreign, other.id, :viewer, :pending)
      foreign_row = Accounts.get_org_membership!(foreign.id, other.id, authorize?: false)

      {:ok, lv, _html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations")

      render_click(lv, "approve", %{"id" => foreign_row.id})
      render_click(lv, "reject", %{"id" => foreign_row.id})
      assert status_of(foreign, other) == :pending
    end

    test "turns away an editor and a viewer", %{conn: conn} = ctx do
      for role <- [:editor, :viewer] do
        member = seed_user()
        row(member, ctx.site.id, role, :active)

        assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
                 conn |> org_conn(ctx.site) |> log_in(member) |> live(~p"/editor/registrations")
      end
    end

    test "the settings form turns approval on for this site only", %{conn: conn} = ctx do
      other = org("regqueue-settings-other")

      {:ok, lv, _html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations")

      html =
        lv
        |> form("#registration-settings-form", registration: %{"approval_required" => "true"})
        |> render_submit()

      assert html =~ "Registration settings saved."

      assert {:ok, [%{approval_required: true}]} =
               CMS.list_site_registration(tenant: ctx.site.id, authorize?: false)

      assert {:ok, []} = CMS.list_site_registration(tenant: other.id, authorize?: false)
    end

    test "the settings form saves the single sign-on switch on its own", %{conn: conn} = ctx do
      # The switch is offered only to a site with its own provider (#2515).
      Ash.Seed.seed!(KilnCMS.CMS.SiteSsoProvider, %{
        org_id: ctx.site.id,
        issuer: "https://idp.example.com",
        client_id: "kiln"
      })

      {:ok, lv, html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations")

      assert html =~ "Applies only if this site has its own single sign-on"

      html =
        lv
        |> form("#registration-settings-form",
          registration: %{"approval_required" => "false", "approval_for_site_sso" => "true"}
        )
        |> render_submit()

      assert html =~ "Registration settings saved."

      assert {:ok, [%{approval_required: false, approval_for_site_sso: true}]} =
               CMS.list_site_registration(tenant: ctx.site.id, authorize?: false)

      assert lv
             |> element("#registration-settings-form input[type=checkbox][checked]")
             |> render() =~
               "approval_for_site_sso"
    end

    @tag :console_host_declared
    test "adding a waiting applicant's address on the Team page approves them",
         %{conn: conn} = ctx do
      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(seed_user(:admin)) |> live(~p"/editor/team")

      html =
        lv
        |> form("#add-member-form", %{
          "member" => %{"email" => to_string(ctx.applicant.email), "role" => "editor"}
        })
        |> render_submit()

      assert html =~ "Their registration on this site is approved, and they are now a member."
      assert status_of(ctx.applicant, ctx.site) == :active
      assert html =~ "1 registration is waiting for approval"
    end

    @tag :console_host_declared
    test "adding a rejected applicant's address says the rejection was overridden",
         %{conn: conn} = ctx do
      rejected = seed_user()

      Ash.Seed.seed!(OrgMembership, %{
        user_id: rejected.id,
        organization_id: ctx.site.id,
        role: :viewer,
        status: :rejected,
        decided_at: DateTime.add(DateTime.utc_now(), -60)
      })

      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(seed_user(:admin)) |> live(~p"/editor/team")

      html =
        lv
        |> form("#add-member-form", %{"member" => %{"email" => to_string(rejected.email)}})
        |> render_submit()

      assert html =~ "had been rejected; it&#39;s now approved"
      assert status_of(rejected, ctx.site) == :active
    end

    @tag :console_host_declared
    test "the Team page points at the queue", %{conn: conn} = ctx do
      {:ok, _lv, html} =
        conn |> org_conn(ctx.site) |> log_in(seed_user(:admin)) |> live(~p"/editor/team")

      assert html =~ "2 registrations are waiting for approval"
      refute html =~ to_string(ctx.applicant.email)
    end
  end

  describe "erasing unconfirmed rejections (#2514)" do
    setup do
      site = org("regerase")
      unconfirmed = seed_user(:viewer, %{confirmed_at: nil})

      row =
        Ash.Seed.seed!(OrgMembership, %{
          user_id: unconfirmed.id,
          organization_id: site.id,
          role: :viewer,
          status: :pending,
          created_account: true
        })

      confirmed = seed_user()
      row(confirmed, site.id, :viewer, :pending)

      %{site: site, unconfirmed: unconfirmed, row: row, confirmed: confirmed}
    end

    defp erase_unconfirmed!(site) do
      CMS.save_site_registration!(
        %{approval_required: true, rejected_accounts: :erase_unconfirmed},
        actor: seed_user(:admin),
        tenant: site.id
      )
    end

    test "the settings form saves the choice, and says what erasing means", %{conn: conn} = ctx do
      {:ok, lv, html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations")

      assert html =~ "Erasing can&#39;t be undone"
      assert html =~ "who confirmed their address is always kept"
      assert html =~ "An erased address can register again"

      html =
        lv
        |> form("#registration-settings-form",
          registration: %{
            "approval_required" => "true",
            "rejected_accounts" => "erase_unconfirmed"
          }
        )
        |> render_submit()

      assert html =~ "Registration settings saved."

      assert {:ok, [%{rejected_accounts: :erase_unconfirmed, approval_required: true}]} =
               CMS.list_site_registration(tenant: ctx.site.id, authorize?: false)

      # Anything else a client sends keeps.
      lv
      |> element("#registration-settings-form")
      |> render_submit(%{"registration" => %{"rejected_accounts" => "erase_everything"}})

      assert {:ok, [%{rejected_accounts: :keep}]} =
               CMS.list_site_registration(tenant: ctx.site.id, authorize?: false)
    end

    test "the unconfirmed row's confirmation warns of the erasure, and rejecting erases",
         %{conn: conn} = ctx do
      erase_unconfirmed!(ctx.site)

      {:ok, lv, _html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations")

      button = lv |> element("#reject-#{ctx.row.id}") |> render()
      assert button =~ ~s(phx-value-erase="true")
      # Predicted for this row (#2515): plainly erased.
      assert button =~ "The account is erased: its address was never confirmed"

      assert button =~ "Erasing can&#39;t be undone, and an erased address can register again."

      # A confirmed applicant is never erased, so its dialog does not say so.
      confirmed_row =
        Accounts.get_org_membership!(ctx.confirmed.id, ctx.site.id, authorize?: false)

      confirmed_button = lv |> element("#reject-#{confirmed_row.id}") |> render()
      assert confirmed_button =~ ~s(phx-value-erase="false")
      refute confirmed_button =~ "erased"

      html = lv |> element("#reject-#{ctx.row.id}") |> render_click()

      assert html =~ "Rejected #{ctx.unconfirmed.email} and erased the account."
      assert %DateTime{} = Accounts.get_user!(ctx.unconfirmed.id, authorize?: false).anonymized_at
      assert status_of(ctx.unconfirmed, ctx.site) == :rejected
    end

    test "with the site keeping rejected accounts, the dialog and the click erase nothing",
         %{conn: conn} = ctx do
      {:ok, lv, _html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(site_admin(ctx.site))
        |> live(~p"/editor/registrations")

      button = lv |> element("#reject-#{ctx.row.id}") |> render()
      assert button =~ ~s(phx-value-erase="false")
      refute button =~ "erased"

      # A pushed `erase` is only a request: the site's setting keeps.
      html = render_click(lv, "reject", %{"id" => ctx.row.id, "erase" => "true"})
      assert html =~ "The account was kept"
      assert Accounts.get_user!(ctx.unconfirmed.id, authorize?: false).anonymized_at == nil
    end

    # #2515: deciding takes a standing site admin. A temporary one reads the
    # queue, is offered nothing to click, and a pushed event is refused.
    test "a temporary site admin sees the queue but cannot decide it, and nothing is erased",
         %{conn: conn} = ctx do
      erase_unconfirmed!(ctx.site)
      temporary = seed_user()

      Ash.Seed.seed!(OrgMembership, %{
        user_id: temporary.id,
        organization_id: ctx.site.id,
        role: :editor,
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

      {:ok, lv, html} =
        conn
        |> org_conn(ctx.site)
        |> log_in(temporary)
        |> live(~p"/editor/registrations")

      assert html =~ to_string(ctx.unconfirmed.email)
      assert has_element?(lv, "#registrations-read-only", "only a standing admin")
      refute has_element?(lv, "#reject-#{ctx.row.id}")

      html = render_click(lv, "reject", %{"id" => ctx.row.id, "erase" => "true"})
      assert html =~ "You don&#39;t have permission to decide registrations on this site."
      assert status_of(ctx.unconfirmed, ctx.site) == :pending
      assert Accounts.get_user!(ctx.unconfirmed.id, authorize?: false).anonymized_at == nil
    end
  end

  # #2515: what is still open after #3848, as the console shows it.
  describe "bulk rejection" do
    setup do
      site = org("regbulk")
      admin = site_admin(site)
      old = DateTime.add(DateTime.utc_now(), -10 * 86_400)

      waiting = fn confirmed_at, inserted_at ->
        user = seed_user(:viewer, %{confirmed_at: confirmed_at})

        membership =
          Ash.Seed.seed!(OrgMembership, %{
            user_id: user.id,
            organization_id: site.id,
            role: :viewer,
            status: :pending,
            inserted_at: inserted_at
          })

        {user, membership}
      end

      {confirmed, confirmed_row} = waiting.(DateTime.utc_now(), old)
      {old_unconfirmed, old_row} = waiting.(nil, old)
      {new_unconfirmed, new_row} = waiting.(nil, DateTime.utc_now())

      %{
        site: site,
        admin: admin,
        confirmed: {confirmed, confirmed_row},
        old_unconfirmed: {old_unconfirmed, old_row},
        new_unconfirmed: {new_unconfirmed, new_row}
      }
    end

    test "a row decided on its own leaves the selection", %{conn: conn} = ctx do
      {_confirmed, confirmed_row} = ctx.confirmed
      {_new, new_row} = ctx.new_unconfirmed

      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      lv |> element("#select-#{confirmed_row.id}") |> render_click()
      lv |> element("#select-#{new_row.id}") |> render_click()
      assert has_element?(lv, "#registrations-bulk-bar", "2 selected")

      lv |> element("#approve-#{confirmed_row.id}") |> render_click()

      assert has_element?(lv, "#registrations-bulk-bar", "1 selected")
      button = lv |> element("#registrations-bulk-reject") |> render()
      assert button =~ "Reject the selected registration?"
    end

    test "selected rows, confirmed included, are rejected and counted", %{conn: conn} = ctx do
      {confirmed, confirmed_row} = ctx.confirmed
      {_new, new_row} = ctx.new_unconfirmed

      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      refute has_element?(lv, "#registrations-bulk-bar")
      lv |> element("#select-#{confirmed_row.id}") |> render_click()
      lv |> element("#select-#{new_row.id}") |> render_click()

      assert has_element?(lv, "#registrations-bulk-bar", "2 selected")
      button = lv |> element("#registrations-bulk-reject") |> render()
      assert button =~ "Reject 2 selected registrations?"

      lv |> element("#registrations-bulk-reject") |> render_click()
      html = render_async(lv, 2_000)

      assert html =~ "2 rejected, 2 kept, 0 skipped."
      assert status_of(confirmed, ctx.site) == :rejected
      refute has_element?(lv, "#registration-#{confirmed_row.id}")
      refute has_element?(lv, "#registrations-bulk-bar")
      {old_unconfirmed, _row} = ctx.old_unconfirmed
      assert status_of(old_unconfirmed, ctx.site) == :pending
    end

    test "unconfirmed rows older than N days, never a confirmed or newer one",
         %{conn: conn} = ctx do
      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      assert lv |> element("#registrations-bulk-older") |> render() =~
               "Nobody who confirmed is rejected."

      lv |> form("#registrations-bulk-older-form", bulk: %{"days" => "7"}) |> render_submit()
      html = render_async(lv, 2_000)

      assert html =~ "1 rejected, 1 kept, 0 skipped."
      {old_unconfirmed, _} = ctx.old_unconfirmed
      {new_unconfirmed, _} = ctx.new_unconfirmed
      {confirmed, _} = ctx.confirmed
      assert status_of(old_unconfirmed, ctx.site) == :rejected
      assert status_of(new_unconfirmed, ctx.site) == :pending
      assert status_of(confirmed, ctx.site) == :pending
    end

    test "a day count out of range rejects nothing", %{conn: conn} = ctx do
      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      for days <- ["0", "366", "ten"] do
        html =
          lv
          |> form("#registrations-bulk-older-form", bulk: %{"days" => days})
          |> render_submit()

        assert html =~ "Enter a number of days from 1 to 365."
      end

      {old_unconfirmed, _} = ctx.old_unconfirmed
      assert status_of(old_unconfirmed, ctx.site) == :pending
    end

    test "with erasure on, the confirmation says accounts may be erased", %{conn: conn} = ctx do
      CMS.save_site_registration!(
        %{approval_required: true, rejected_accounts: :erase_unconfirmed},
        actor: seed_user(:admin),
        tenant: ctx.site.id
      )

      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      assert lv |> element("#registrations-bulk-older") |> render() =~
               "erased if nothing else uses it"
    end

    test "a temporary site admin is offered no selection, and pushed events reject nothing",
         %{conn: conn} = ctx do
      temporary = seed_user()

      Ash.Seed.seed!(OrgMembership, %{
        user_id: temporary.id,
        organization_id: ctx.site.id,
        role: :editor,
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

      {_confirmed, confirmed_row} = ctx.confirmed

      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(temporary) |> live(~p"/editor/registrations")

      refute has_element?(lv, "#select-#{confirmed_row.id}")
      refute has_element?(lv, "#registrations-bulk-older-form")

      render_click(lv, "toggle_select", %{"id" => confirmed_row.id})
      render_click(lv, "bulk_reject_selected", %{})
      render_submit(lv, "bulk_reject_older", %{"bulk" => %{"days" => "7"}})

      {confirmed, _} = ctx.confirmed
      {old_unconfirmed, _} = ctx.old_unconfirmed
      assert status_of(confirmed, ctx.site) == :pending
      assert status_of(old_unconfirmed, ctx.site) == :pending
    end
  end

  # #2515: on a site that erases, each unconfirmed row's confirmation says
  # whether its account is erased or kept, from a prediction the page makes;
  # the rejection still decides under the lock, and the flash says what it did.
  describe "the reject confirmation predicts the erasure row by row (#2515)" do
    setup do
      site = org("regpredict")

      CMS.save_site_registration!(
        %{approval_required: true, rejected_accounts: :erase_unconfirmed},
        actor: seed_user(:admin),
        tenant: site.id
      )

      %{site: site, admin: site_admin(site)}
    end

    # An unconfirmed applicant whose registration created the account.
    defp erasable_applicant(site, user_attrs \\ %{}) do
      user = seed_user(:viewer, Map.merge(%{confirmed_at: nil}, user_attrs))

      membership =
        Ash.Seed.seed!(OrgMembership, %{
          user_id: user.id,
          organization_id: site.id,
          role: :viewer,
          status: :pending,
          created_account: true
        })

      {user, membership}
    end

    test "an account used for more than this registration is plainly kept, and the click keeps it",
         %{conn: conn} = ctx do
      {kept, kept_row} = erasable_applicant(ctx.site)
      # Another site's membership: the reason is not shown here, only "kept".
      row(kept, org("regpredict-other").id, :viewer, :active)

      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      button = lv |> element("#reject-#{kept_row.id}") |> render()
      assert button =~ ~s(phx-value-erase="false")
      assert button =~ "The account is kept, since it&#39;s used for more than this registration"
      refute button =~ "erased"

      html = lv |> element("#reject-#{kept_row.id}") |> render_click()
      assert html =~ "Rejected #{kept.email}."
      refute html =~ "erased the account"
      assert Accounts.get_user!(kept.id, authorize?: false).anonymized_at == nil
    end

    test "a row predicted kept is not erased though it became erasable before the click",
         %{conn: conn} = ctx do
      {kept, kept_row} = erasable_applicant(ctx.site, %{audiences: [:member]})

      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      assert lv |> element("#reject-#{kept_row.id}") |> render() =~ "The account is kept"

      # What kept it is gone by the time the admin confirms.
      Ash.Seed.update!(kept, %{audiences: []})

      html = lv |> element("#reject-#{kept_row.id}") |> render_click()
      assert html =~ "Rejected #{kept.email}."
      refute html =~ "erased the account"
      assert Accounts.get_user!(kept.id, authorize?: false).anonymized_at == nil
    end

    test "a row predicted erased that is kept by the time it runs: the flash says kept",
         %{conn: conn} = ctx do
      {applicant, row} = erasable_applicant(ctx.site)

      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      assert lv |> element("#reject-#{row.id}") |> render() =~ "The account is erased"

      Ash.Seed.update!(applicant, %{audiences: [:member]})

      html = lv |> element("#reject-#{row.id}") |> render_click()
      assert html =~ "The account was kept"
      assert Accounts.get_user!(applicant.id, authorize?: false).anonymized_at == nil
    end

    test "a selection says how many are erased and how many kept, and erases only those",
         %{conn: conn} = ctx do
      {erasable, erasable_row} = erasable_applicant(ctx.site)
      {kept, kept_row} = erasable_applicant(ctx.site, %{audiences: [:member]})
      confirmed = seed_user()
      confirmed_row = row(confirmed, ctx.site.id, :viewer, :pending)

      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      for row <- [erasable_row, kept_row, confirmed_row],
          do: lv |> element("#select-#{row.id}") |> render_click()

      button = lv |> element("#registrations-bulk-reject") |> render()
      assert button =~ "Reject 3 selected registrations?"
      assert button =~ "1 account is erased and 2 kept. Erasing can&#39;t be undone."

      # The kept one's reason goes before the run: it is still not erased.
      Ash.Seed.update!(kept, %{audiences: []})

      lv |> element("#registrations-bulk-reject") |> render_click()
      html = render_async(lv, 2_000)

      assert html =~ "3 rejected (1 accounts erased, 2 kept), 0 skipped."
      assert %DateTime{} = Accounts.get_user!(erasable.id, authorize?: false).anonymized_at
      assert Accounts.get_user!(kept.id, authorize?: false).anonymized_at == nil
      assert status_of(confirmed, ctx.site) == :rejected
    end

    test "a selection with nothing to erase says so", %{conn: conn} = ctx do
      {_kept, kept_row} = erasable_applicant(ctx.site, %{audiences: [:member]})

      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      lv |> element("#select-#{kept_row.id}") |> render_click()

      assert lv |> element("#registrations-bulk-reject") |> render() =~
               "No account is erased; every one is kept."
    end

    test "turning erasure on re-reads the lists with the predictions", %{conn: conn} do
      site = org("regpredict-off")
      {_applicant, row} = erasable_applicant(site)

      {:ok, lv, _html} =
        conn |> org_conn(site) |> log_in(site_admin(site)) |> live(~p"/editor/registrations")

      refute lv |> element("#reject-#{row.id}") |> render() =~ "erased"

      lv
      |> form("#registration-settings-form", %{
        "registration" => %{
          "approval_required" => "true",
          "rejected_accounts" => "erase_unconfirmed"
        }
      })
      |> render_submit()

      assert lv |> element("#reject-#{row.id}") |> render() =~ "The account is erased"
    end
  end

  describe "the site single sign-on switch (#2515)" do
    test "without a provider it is disabled, links to set one up, and a stored on stays",
         %{conn: conn} do
      site = org("regsso-none")

      CMS.save_site_registration!(%{approval_for_site_sso: true},
        actor: seed_user(:admin),
        tenant: site.id
      )

      {:ok, lv, _html} =
        conn |> org_conn(site) |> log_in(site_admin(site)) |> live(~p"/editor/registrations")

      assert has_element?(
               lv,
               "#registration-settings-form input[type=checkbox][name='registration[approval_for_site_sso]'][disabled][checked]"
             )

      assert has_element?(lv, "#registration-site-sso-off a[href='/editor/site-sso']")

      # A save of the other settings posts the disabled box's hidden "false".
      lv
      |> element("#registration-settings-form")
      |> render_submit(%{
        "registration" => %{"approval_required" => "true", "approval_for_site_sso" => "false"}
      })

      assert {:ok, [%{approval_required: true, approval_for_site_sso: true}]} =
               CMS.list_site_registration(tenant: site.id, authorize?: false)
    end

    test "with a provider it is offered", %{conn: conn} do
      site = org("regsso-some")

      Ash.Seed.seed!(KilnCMS.CMS.SiteSsoProvider, %{
        org_id: site.id,
        issuer: "https://idp.example.com",
        client_id: "kiln"
      })

      {:ok, lv, _html} =
        conn |> org_conn(site) |> log_in(site_admin(site)) |> live(~p"/editor/registrations")

      refute has_element?(lv, "#registration-site-sso-off")

      refute has_element?(
               lv,
               "#registration-settings-form input[name='registration[approval_for_site_sso]'][disabled]"
             )
    end
  end

  describe "turning away unconfirmed registrations (#2515)" do
    defp stored_expiry(site) do
      {:ok, [row]} = CMS.list_site_registration(tenant: site.id, authorize?: false)
      row.expire_unconfirmed_after_days
    end

    test "a standing admin sets it, the intro says so, and a blank turns it off",
         %{conn: conn} do
      site = org("regexpiry-set")

      {:ok, lv, _html} =
        conn |> org_conn(site) |> log_in(site_admin(site)) |> live(~p"/editor/registrations")

      refute has_element?(lv, "#registrations-expiry-on")
      refute has_element?(lv, "#registration-expiry-standing-only")
      refute has_element?(lv, "#registration-expiry-job-off")
      assert has_element?(lv, "#registration-expiry-hint", "turns away everyone already waiting")

      html =
        lv
        |> form("#registration-settings-form",
          registration: %{"expire_unconfirmed_after_days" => "30"}
        )
        |> render_submit()

      assert html =~ "Registration settings saved."
      assert stored_expiry(site) == 30
      assert has_element?(lv, "#registrations-expiry-on", "after 30 days")

      assert has_element?(
               lv,
               "#registration-settings-form input[name='registration[expire_unconfirmed_after_days]'][value='30']"
             )

      lv
      |> form("#registration-settings-form",
        registration: %{"expire_unconfirmed_after_days" => ""}
      )
      |> render_submit()

      assert stored_expiry(site) == nil
      refute has_element?(lv, "#registrations-expiry-on")
    end

    test "an out-of-range value is refused and the stored one kept", %{conn: conn} do
      site = org("regexpiry-range")

      CMS.save_site_registration!(%{expire_unconfirmed_after_days: 14},
        authorize?: false,
        tenant: site.id
      )

      {:ok, lv, _html} =
        conn |> org_conn(site) |> log_in(site_admin(site)) |> live(~p"/editor/registrations")

      html =
        lv
        |> element("#registration-settings-form")
        |> render_submit(%{"registration" => %{"expire_unconfirmed_after_days" => "0"}})

      refute html =~ "Registration settings saved."
      assert stored_expiry(site) == 14
    end

    # The `:save` upsert overwrites every field it is given; the page always
    # gives it the stored expiry when the post has none.
    test "saving the other switches keeps a stored expiry", %{conn: conn} do
      site = org("regexpiry-keep")

      CMS.save_site_registration!(%{expire_unconfirmed_after_days: 14},
        authorize?: false,
        tenant: site.id
      )

      {:ok, lv, _html} =
        conn |> org_conn(site) |> log_in(site_admin(site)) |> live(~p"/editor/registrations")

      lv
      |> element("#registration-settings-form")
      |> render_submit(%{"registration" => %{"approval_required" => "true"}})

      assert {:ok, [%{approval_required: true, expire_unconfirmed_after_days: 14}]} =
               CMS.list_site_registration(tenant: site.id, authorize?: false)

      lv
      |> form("#registration-settings-form", registration: %{"approval_required" => "false"})
      |> render_submit()

      assert {:ok, [%{approval_required: false, expire_unconfirmed_after_days: 14}]} =
               CMS.list_site_registration(tenant: site.id, authorize?: false)
    end

    test "a temporary site admin sees it disabled, and saving keeps the stored value",
         %{conn: conn} do
      site = org("regexpiry-temp")

      CMS.save_site_registration!(%{expire_unconfirmed_after_days: 14},
        authorize?: false,
        tenant: site.id
      )

      temporary = seed_user()

      Ash.Seed.seed!(OrgMembership, %{
        user_id: temporary.id,
        organization_id: site.id,
        role: :editor,
        status: :active,
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
      })

      {:ok, lv, _html} =
        conn |> org_conn(site) |> log_in(temporary) |> live(~p"/editor/registrations")

      assert has_element?(
               lv,
               "#registration-settings-form input[name='registration[expire_unconfirmed_after_days]'][disabled]"
             )

      assert has_element?(lv, "#registration-expiry-standing-only", "standing admin")

      # A crafted post of a new value is ignored: the stored one is sent.
      html =
        lv
        |> element("#registration-settings-form")
        |> render_submit(%{
          "registration" => %{
            "approval_required" => "true",
            "expire_unconfirmed_after_days" => "1"
          }
        })

      assert html =~ "Registration settings saved."

      assert {:ok, [%{approval_required: true, expire_unconfirmed_after_days: 14}]} =
               CMS.list_site_registration(tenant: site.id, authorize?: false)
    end

    test "the hint says a turned-away applicant who confirms waits again", %{conn: conn} do
      site = org("regexpiry-hint")

      {:ok, lv, _html} =
        conn |> org_conn(site) |> log_in(site_admin(site)) |> live(~p"/editor/registrations")

      assert has_element?(
               lv,
               "#registration-expiry-hint",
               "who confirms their address later goes back on the waiting list"
             )

      refute render(lv) =~ "can&#39;t register here again; once it&#39;s confirmed"
    end

    test "the Rejected list marks a row the expiry turned away, and only that one",
         %{conn: conn} do
      site = org("regexpiry-badge")
      expired = expired_row(site)
      by_admin = seed_user(:viewer, %{confirmed_at: nil})
      admin_rejected = row(by_admin, site.id, :viewer, :pending)
      Accounts.reject_registration!(admin_rejected, %{}, authorize?: false)

      {:ok, lv, _html} =
        conn
        |> org_conn(site)
        |> log_in(site_admin(site))
        |> live(~p"/editor/registrations?status=rejected")

      assert has_element?(
               lv,
               "#registration-#{expired.id} #registration-expired-#{expired.id}",
               "Turned away automatically"
             )

      assert has_element?(lv, "#registration-#{admin_rejected.id}")
      refute has_element?(lv, "#registration-expired-#{admin_rejected.id}")
    end
  end

  describe "an address rejected here (#2515)" do
    setup do
      site = org("regrejected")
      admin = site_admin(site)
      rejected = seed_user()
      row(rejected, site.id, :viewer, :rejected)
      %{site: site, admin: admin, rejected: rejected}
    end

    test "inviting it warns as it is typed and after it is sent", %{conn: conn} = ctx do
      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      refute has_element?(lv, "#registrations-invite-rejected")

      lv
      |> form("#registrations-invite-form", invite: %{"email" => to_string(ctx.rejected.email)})
      |> render_change()

      assert has_element?(lv, "#registrations-invite-rejected", "was rejected")

      lv
      |> form("#registrations-invite-form", invite: %{"email" => "fresh-#{uniq()}@example.com"})
      |> render_change()

      refute has_element?(lv, "#registrations-invite-rejected")

      html =
        lv
        |> form("#registrations-invite-form",
          invite: %{"email" => to_string(ctx.rejected.email), "role" => "viewer"}
        )
        |> render_submit()

      assert html =~ "Their registration here was rejected; if they accept, they join anyway."
      [%{invitation: invitation}] = :sys.get_state(lv.pid).socket.assigns.invitations
      assert has_element?(lv, "#registrations-invitation-rejected-#{invitation.id}")

      assert lv |> element("#registrations-resend-#{invitation.id}") |> render() =~
               "Their registration here was rejected"
    end

    test "resending any invitation asks first", %{conn: conn} = ctx do
      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(ctx.admin) |> live(~p"/editor/registrations")

      lv
      |> form("#registrations-invite-form",
        invite: %{"email" => "fresh-#{uniq()}@example.com", "role" => "viewer"}
      )
      |> render_submit()

      [%{invitation: invitation}] = :sys.get_state(lv.pid).socket.assigns.invitations
      refute has_element?(lv, "#registrations-invitation-rejected-#{invitation.id}")
      button = lv |> element("#registrations-resend-#{invitation.id}") |> render()
      assert button =~ "again? The old link stops working."
      refute button =~ "was rejected"
    end

    @tag :console_host_declared
    test "the Team page warns too", %{conn: conn} = ctx do
      {:ok, lv, _html} =
        conn |> org_conn(ctx.site) |> log_in(seed_user(:admin)) |> live(~p"/editor/team")

      lv
      |> form("#add-member-form", member: %{"email" => to_string(ctx.rejected.email)})
      |> render_change()

      assert has_element?(lv, "#add-member-rejected", "was rejected")
    end
  end

  describe "a pending account against its approved twin" do
    setup do
      org_id = Accounts.default_org_id()
      pending = seed_user()
      row(pending, org_id, :admin, :pending)
      approved = seed_user()
      row(approved, org_id, :admin, :active)
      %{pending: pending, approved: approved}
    end

    test "the console refuses the pending account", %{pending: pending, approved: approved} do
      assert {:error, {:redirect, %{to: to}}} =
               build_conn() |> log_in(pending) |> live(~p"/editor")

      refute to == "/editor"

      assert {:ok, _lv, _html} = build_conn() |> log_in(approved) |> live(~p"/editor")
    end

    test "an admin export refuses the pending account", %{pending: pending, approved: approved} do
      refused = build_conn() |> log_in(pending) |> get(~p"/editor/security-log/export.csv")
      assert refused.status in [302, 403]

      allowed = build_conn() |> log_in(approved) |> get(~p"/editor/security-log/export.csv")
      assert allowed.status == 200
    end

    test "the headless sign-in reports no role", %{pending: pending, approved: approved} do
      for {user, role} <- [{pending, "none"}, {approved, "admin"}] do
        conn =
          build_conn()
          |> put_req_header("content-type", "application/json")
          |> post("/api/auth/sign_in", %{email: to_string(user.email), password: @password})

        assert %{"user" => %{"role" => ^role}} = json_response(conn, 201)
      end
    end
  end

  describe "/account" do
    test "says the registration is waiting, or was not approved, and nothing otherwise" do
      org_id = Accounts.default_org_id()

      for {status, text} <- [
            {:pending, "Waiting for approval on"},
            {:rejected, "Your registration on"}
          ] do
        user = seed_user()
        row(user, org_id, :viewer, status)

        {:ok, lv, html} = build_conn() |> log_in(user) |> live(~p"/account")
        assert has_element?(lv, "#registration-status", text)
        assert html =~ text
      end

      member = seed_user()
      row(member, org_id, :viewer, :active)
      {:ok, lv, _html} = build_conn() |> log_in(member) |> live(~p"/account")
      refute has_element?(lv, "#registration-status")
    end

    # #2516: approving an unconfirmed applicant is refused, and a magic-link
    # sign-in does not confirm, so the page has to say how to get unstuck.
    test "tells an unconfirmed applicant to confirm first, via a password reset" do
      user = seed_user(:viewer, %{confirmed_at: nil})
      row(user, Accounts.default_org_id(), :viewer, :pending)

      conn = log_in(build_conn(), user)
      {:ok, lv, _html} = live(conn, ~p"/account")

      assert has_element?(lv, "#registration-status #confirm-first", "Confirm your email address")
      assert has_element?(lv, ~s|#confirm-first a[href="/reset"]|, "Reset your password")

      assert has_element?(
               lv,
               "#confirm-first #resend-confirmation",
               "Send a new confirmation email"
             )

      # #2607 replaced the "if it's still valid" line with the control.
      refute render(lv) =~ "still valid"

      # The link lands on the reset request form for a signed-in applicant too.
      assert conn |> get(~p"/reset") |> html_response(200)
    end

    test "says nothing about confirming to a confirmed applicant" do
      user = seed_user()
      row(user, Accounts.default_org_id(), :viewer, :pending)

      {:ok, lv, _html} = build_conn() |> log_in(user) |> live(~p"/account")

      assert has_element?(lv, "#registration-status", "Waiting for approval on")
      refute has_element?(lv, "#confirm-first")
    end

    test "says nothing about confirming when no registration is waiting" do
      org_id = Accounts.default_org_id()

      # Unconfirmed with no row at all, and unconfirmed with a rejected one:
      # only a pending registration waits on the confirmation.
      bare = seed_user(:viewer, %{confirmed_at: nil})
      {:ok, lv, _html} = build_conn() |> log_in(bare) |> live(~p"/account")
      refute has_element?(lv, "#confirm-first")

      rejected = seed_user(:viewer, %{confirmed_at: nil})
      row(rejected, org_id, :viewer, :rejected)
      {:ok, lv, _html} = build_conn() |> log_in(rejected) |> live(~p"/account")
      assert has_element?(lv, "#registration-status", "Your registration on")
      refute has_element?(lv, "#confirm-first")
    end
  end

  # #2515: a registration the site's expiry turned away.
  describe "/account: a registration that expired" do
    test "an unconfirmed applicant is told to confirm, and offered a new link" do
      expired = expired_row(Accounts.default_org())
      applicant = applicant_of(expired)

      {:ok, lv, _html} = build_conn() |> log_in(applicant) |> live(~p"/account")

      assert has_element?(
               lv,
               "#registration-#{expired.id}",
               "expired because your email address wasn"
             )

      refute has_element?(lv, "#registration-status", "wasn't approved")
      assert has_element?(lv, "#confirm-first #resend-confirmation")
      refute has_element?(lv, "#requeue-registration-#{expired.id}")
    end

    test "a confirmed applicant asks to be considered again, and waits again" do
      site = Accounts.default_org()
      expired = expired_row(site, confirmed?: true)
      applicant = applicant_of(expired)

      {:ok, lv, _html} = build_conn() |> log_in(applicant) |> live(~p"/account")

      assert has_element?(
               lv,
               "#registration-#{expired.id}",
               "expired before your address was confirmed"
             )

      refute has_element?(lv, "#confirm-first")

      html = lv |> element("#requeue-registration-#{expired.id}") |> render_click()

      assert html =~ "You&#39;re back on the waiting list."
      assert has_element?(lv, "#registration-#{expired.id}", "Waiting for approval on")
      refute has_element?(lv, "#requeue-registration-#{expired.id}")
      assert status_of(applicant, site) == :pending
    end

    test "an admin's rejection offers no way back" do
      user = seed_user()
      row(user, Accounts.default_org_id(), :viewer, :rejected)

      {:ok, lv, html} = build_conn() |> log_in(user) |> live(~p"/account")

      assert has_element?(lv, "#registration-status", "Your registration on")
      assert html =~ "wasn&#39;t approved"
      refute html =~ "Ask to be considered again"
    end

    test "the event cannot re-queue another account's registration" do
      site = Accounts.default_org()
      own = expired_row(site, confirmed?: true)
      other = expired_row(org("regexpiry-other"), confirmed?: true)

      {:ok, lv, _html} = build_conn() |> log_in(applicant_of(own)) |> live(~p"/account")

      html = render_click(lv, "requeue_registration", %{"id" => other.id})

      assert html =~ "That registration can&#39;t go back on the waiting list."

      assert %{status: :rejected} =
               Accounts.get_org_membership!(other.user_id, other.organization_id,
                 authorize?: false
               )

      assert status_of(applicant_of(own), site) == :rejected
    end
  end

  # #2607: a new confirmation email, from the `#confirm-first` hint.
  describe "/account: a new confirmation email" do
    import Swoosh.TestAssertions

    alias KilnCMS.Accounts.AccountThrottle

    defp unconfirmed_applicant(status \\ :pending) do
      user = seed_user(:viewer, %{confirmed_at: nil})
      row(user, Accounts.default_org_id(), :viewer, status)
      on_exit(fn -> AccountThrottle.reset(to_string(user.email)) end)
      user
    end

    defp mails_to(user) do
      KilnCMS.DataCase.drain_oban()
      collect_mails(to_string(user.email), [])
    end

    defp collect_mails(address, acc) do
      receive do
        {:email, %{to: [{_, ^address}]} = mail} -> collect_mails(address, [mail | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    test "sends a fresh link and says where, and for how long" do
      user = unconfirmed_applicant()
      {:ok, lv, _html} = build_conn() |> log_in(user) |> live(~p"/account")

      html = lv |> element("#resend-confirmation") |> render_click()

      assert html =~ "We&#39;ve sent a new confirmation link to #{user.email}"
      assert html =~ "It works for 3 days."
      assert [mail] = mails_to(user)
      assert mail.html_body =~ "/confirm_new_user/"
    end

    test "replaying the event cannot mail past the address's budget" do
      budget = AccountThrottle.defaults()[:confirmation_resend_mail_budget]
      user = unconfirmed_applicant()
      {:ok, lv, _html} = build_conn() |> log_in(user) |> live(~p"/account")

      for _ <- 1..budget, do: render_click(lv, "resend_confirmation", %{})
      html = render_click(lv, "resend_confirmation", %{})
      render_click(lv, "resend_confirmation", %{})

      assert html =~ "You&#39;ve asked for several emails in the last hour. Try again later."
      assert length(mails_to(user)) == budget
    end

    test "an account confirmed since the page loaded gets nothing" do
      user = unconfirmed_applicant()
      {:ok, lv, _html} = build_conn() |> log_in(user) |> live(~p"/account")

      KilnCMS.Repo.query!("UPDATE users SET confirmed_at = now() WHERE id = $1", [
        Ecto.UUID.dump!(user.id)
      ])

      html = lv |> element("#resend-confirmation") |> render_click()

      assert html =~ "Your email address is already confirmed."
      refute has_element?(lv, "#confirm-first")
      assert mails_to(user) == []
      assert_no_email_sent()
    end

    test "a registration rejected since the page loaded gets nothing" do
      user = unconfirmed_applicant()
      {:ok, lv, _html} = build_conn() |> log_in(user) |> live(~p"/account")

      KilnCMS.Repo.query!(
        "UPDATE org_memberships SET status = 'rejected' WHERE user_id = $1",
        [Ecto.UUID.dump!(user.id)]
      )

      lv |> element("#resend-confirmation") |> render_click()

      refute has_element?(lv, "#confirm-first")
      assert mails_to(user) == []
    end

    test "a page that never showed the control sends nothing for the event" do
      for user <- [
            unconfirmed_applicant(:rejected),
            seed_user(:viewer, %{confirmed_at: nil}),
            (fn ->
               confirmed = seed_user()
               row(confirmed, Accounts.default_org_id(), :viewer, :pending)
               confirmed
             end).()
          ] do
        {:ok, lv, _html} = build_conn() |> log_in(user) |> live(~p"/account")
        refute has_element?(lv, "#resend-confirmation")

        render_click(lv, "resend_confirmation", %{})
        assert mails_to(user) == []
      end
    end
  end

  describe "/account on another site's host" do
    test "names the site the registration is waiting on, wherever it is opened" do
      waiting_on = org("account-waiting")

      CMS.save_site_branding!(%{site_name: "Waiting Site #{uniq()}"},
        authorize?: false,
        tenant: waiting_on.id
      )

      opened_on = org("account-opened")
      user = seed_user()
      row(user, waiting_on.id, :viewer, :pending)
      site_name = KilnCMS.Branding.for_org(waiting_on).site_name

      {:ok, lv, _html} =
        build_conn() |> org_conn(opened_on) |> log_in(user) |> live(~p"/account")

      assert has_element?(lv, "#registration-status", "Waiting for approval on #{site_name}")
      # Said of that site, not of the host it is read on (#2515).
      assert has_element?(lv, "#registration-status", "what's public on that site")
      refute has_element?(lv, "#registration-status", "public here")
    end
  end

  describe "the register form on a tenant host" do
    test "queues the registration on the host's site" do
      site = org("regform")
      CMS.save_site_registration!(%{approval_required: true}, authorize?: false, tenant: site.id)
      email = "regform-#{uniq()}@example.com"

      # An address of its own, so the per-address registration budget other
      # async tests spend from the shared test address cannot refuse this one.
      {conn, _key} = KilnCMS.RateLimitHelpers.client_conn(build_conn())
      {:ok, view, _html} = conn |> org_conn(site) |> live(~p"/register")

      html =
        view
        |> form("form[action='/auth/user/password/register']",
          user: %{email: email, password: @password, password_confirmation: @password}
        )
        |> render_submit()

      assert [user] =
               Accounts.list_users!(authorize?: false)
               |> Enum.filter(&(to_string(&1.email) == email)),
             "no account was created; the form rendered: #{inspect(html)}"

      site_id = site.id

      assert [%{organization_id: ^site_id, status: :pending}] =
               Accounts.list_memberships_for_user!(user.id, authorize?: false)
    end
  end
end
