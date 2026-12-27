defmodule KilnCMS.Security.RetentionNoticeTest do
  @moduledoc """
  A shortened security log retention window is never quiet: every write to
  `KilnCMS.CMS.SiteSecurityLog` records `security_log_retention_changed`
  saying from what to what, and one that shortens the effective window writes
  an unmutable site notice, plus a platform notice when the site has member
  admins, in the same transaction. Lengthening it, or saving it unchanged,
  tells nobody.

  `async: false`: some tests move the operator's floor
  (`:security_log_min_retention_days`) and alerts are turned on for the
  delivery tests (`KilnCMS.Test.SecurityAlerts.enable/0`), both
  `Application.put_env`.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.SiteSecurityLog
  alias KilnCMS.Notifications.Notification
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Security.PruneWorker
  alias KilnCMS.Test.SecurityAlerts

  @moduletag :capture_log

  defp uniq, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      Accounts.User,
      Map.merge(
        %{
          email: "retnotice-#{role}-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp member_admin(o, attrs \\ %{}),
    do: KilnCMS.PostureFixtures.member!(user(:viewer, attrs), o, :admin)

  defp put_floor(days) do
    previous = Application.get_env(:kiln_cms, :security_log_min_retention_days)
    Application.put_env(:kiln_cms, :security_log_min_retention_days, days)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:kiln_cms, :security_log_min_retention_days, previous),
        else: Application.delete_env(:kiln_cms, :security_log_min_retention_days)
    end)
  end

  defp save(days, actor, o), do: Security.set_retention_days(days, actor: actor, tenant: o.id)

  defp events(o) do
    # authorize?: false — reading the log back in a test.
    Security.list_events!(tenant: o.id, authorize?: false)
    |> Enum.filter(&(&1.type == :security_log_retention_changed))
  end

  defp notices(channel),
    do: Enum.filter(SecurityAlerts.dispatches(), &(&1["channel"] == channel))

  describe "a shortened window" do
    test "writes a site notice and, with member admins, a platform notice" do
      o = org("retnotice-lowered")
      admin = member_admin(o)

      assert {:ok, row} = save(90, admin, o)
      assert row.__metadata__.retention_notice? == true

      assert [site] = notices("notice")
      assert site["org_id"] == o.id
      assert site["kind"] == "alerts_silenced"

      assert site["notice"] == %{
               "change" => "security_log_retention_lowered",
               "days" => 90,
               "previous_days" => 365,
               "actor_id" => admin.id
             }

      assert [platform] = notices("platform_notice")
      assert platform["org_id"] == Accounts.default_org_id()

      assert platform["notice"] == %{
               "change" => "site_security_log_retention_lowered",
               "site_id" => o.id,
               "days" => 90,
               "previous_days" => 365,
               "actor_id" => admin.id
             }

      assert [event] = events(o)
      assert event.metadata["change"] == "lowered"
      assert event.metadata["via"] == "admin"
    end

    test "with no member admins, the site notice alone (it reaches the platform admins)" do
      o = org("retnotice-bare")

      assert {:ok, _} = save(90, user(:admin), o)

      assert [%{"notice" => %{"change" => "security_log_retention_lowered"}}] =
               notices("notice")

      assert notices("platform_notice") == []
    end

    test "forever to 400 days, and a reset from 400 to the default, are shortenings" do
      o = org("retnotice-forever")
      admin = member_admin(o)

      {:ok, _} = save(0, admin, o)
      assert SecurityAlerts.dispatches() == []

      {:ok, row} = save(400, admin, o)
      assert row.__metadata__.retention_notice? == true

      assert [%{"notice" => %{"days" => 400, "previous_days" => 0}}] = notices("notice")

      assert :ok = CMS.reset_site_security_log(row, actor: admin, tenant: o.id)

      assert [_forever_to_400, %{"notice" => %{"days" => 365, "previous_days" => 400}}] =
               notices("notice")

      assert [_save_0, _save_400, reset] = Enum.sort_by(events(o), & &1.inserted_at, DateTime)

      assert reset.metadata == %{
               "days" => 365,
               "previous_days" => 400,
               "effective_days" => 365,
               "previous_effective_days" => 400,
               "change" => "lowered",
               "via" => "admin"
             }
    end

    test "with no actor is recorded and noticed as the server's" do
      o = org("retnotice-server")

      # authorize?: false — a write with no actor, as from a console on the
      # server: still recorded, still noticed.
      assert {:ok, _} =
               CMS.save_site_security_log(%{security_log_retention_days: 100},
                 tenant: o.id,
                 authorize?: false
               )

      assert [%{"notice" => notice}] = notices("notice")
      assert notice["change"] == "security_log_retention_lowered"
      assert notice["actor_id"] == nil

      assert [event] = events(o)
      assert event.actor_id == nil
      assert event.metadata["via"] == "server"
      assert event.metadata["change"] == "lowered"
    end

    test "is noticed even when its event is skipped (an actor being erased)" do
      o = org("retnotice-skipped")
      erased = member_admin(o, %{anonymized_at: DateTime.utc_now()})

      # authorize?: false — the policies are not under test; the erased
      # actor is what makes the recorder skip the event.
      assert {:ok, _} =
               CMS.save_site_security_log(%{security_log_retention_days: 90},
                 tenant: o.id,
                 actor: erased,
                 authorize?: false
               )

      assert events(o) == []

      assert [%{"notice" => %{"change" => "security_log_retention_lowered"}}] =
               notices("notice")
    end

    test "fails when the row as it stood cannot be read, and changes nothing" do
      o = org("retnotice-unread")
      admin = member_admin(o)

      assert {:error, _} =
               KilnCMS.OrgSettings.with_actor(:security, nil, fn -> save(90, admin, o) end)

      assert Security.retention_days(o.id) == 365
      assert SecurityAlerts.dispatches() == []
      assert events(o) == []
    end

    test "its event outlives the next prune" do
      o = org("retnotice-prune")
      {:ok, _} = save(90, member_admin(o), o)

      assert :ok = Oban.Testing.perform_job(PruneWorker, %{}, repo: Repo)
      assert [_event] = events(o)
    end
  end

  describe "a lengthened or unchanged window" do
    test "records its direction and notifies nobody" do
      o = org("retnotice-raised")
      admin = member_admin(o)

      {:ok, _} = save(90, admin, o)
      before = SecurityAlerts.dispatches()

      for {days, change} <- [{365, "raised"}, {0, "raised"}, {0, "unchanged"}] do
        assert {:ok, row} = save(days, admin, o)
        assert row.__metadata__.retention_notice? == false
        assert [latest | _] = Enum.sort_by(events(o), & &1.inserted_at, {:desc, DateTime})
        assert latest.metadata["change"] == change
      end

      assert SecurityAlerts.dispatches() == before
    end

    test "365 saved as 365 is unchanged" do
      o = org("retnotice-same")
      {:ok, _} = save(365, member_admin(o), o)

      assert SecurityAlerts.dispatches() == []
      assert [%{metadata: %{"change" => "unchanged"}}] = events(o)
    end

    test "a row stored below the floor counts as the floor: 7 (kept 90) to 120 is raised" do
      o = org("retnotice-low-row")
      Ash.Seed.seed!(SiteSecurityLog, %{org_id: o.id, security_log_retention_days: 7})

      {:ok, _} = save(120, member_admin(o), o)

      assert SecurityAlerts.dispatches() == []
      assert [event] = events(o)

      assert event.metadata == %{
               "days" => 120,
               "previous_days" => 7,
               "effective_days" => 120,
               "previous_effective_days" => 90,
               "change" => "raised",
               "via" => "admin"
             }
    end
  end

  describe "the operator's floor" do
    test "lowered to 7, a site may keep 7 days, and saying so is noticed" do
      put_floor(7)
      o = org("retnotice-floor-7")
      admin = member_admin(o)

      assert {:error, %Ash.Error.Invalid{}} = save(6, admin, o)
      assert {:ok, _} = save(7, admin, o)
      assert Security.retention_days(o.id) == 7

      assert [%{"notice" => %{"days" => 7, "previous_days" => 365}}] = notices("notice")
    end

    test "raised to 400, a site with no row keeps 400, and a reset to it is unchanged" do
      put_floor(400)
      o = org("retnotice-floor-400")
      admin = member_admin(o)

      assert Security.retention_days(o.id) == 400
      assert SiteSecurityLog.effective_days(SiteSecurityLog.default_days()) == 400

      {:ok, row} = save(400, admin, o)
      assert :ok = CMS.reset_site_security_log(row, actor: admin, tenant: o.id)

      assert SecurityAlerts.dispatches() == []
      assert Enum.map(events(o), & &1.metadata["change"]) == ["unchanged", "unchanged"]
    end
  end

  describe "delivery" do
    setup do
      SecurityAlerts.enable()
      :ok
    end

    defp mails do
      Oban.drain_queue(queue: :mail, with_recursion: true)
      collect([])
    end

    defp collect(acc) do
      receive do
        {:email, mail} -> collect([mail | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    test "the site's admins and the platform admins hear which site, and from what to what" do
      o = org("retnotice-deliver")
      admin = member_admin(o)
      platform = user(:admin)
      site_name = KilnCMS.Branding.for_org(o).site_name

      {:ok, _} = save(90, admin, o)
      SecurityAlerts.deliver()

      sent = mails()
      subject = "The security log on #{site_name} now keeps events for less time"

      to_admin = Enum.find(sent, &(elem(hd(&1.to), 1) == to_string(admin.email)))
      to_platform = Enum.find(sent, &(elem(hd(&1.to), 1) == to_string(platform.email)))

      assert to_admin.subject == subject
      assert to_admin.html_body =~ "now kept for 90 days; before, for 365 days"
      assert to_admin.html_body =~ "deleted when the log is next pruned"
      assert to_admin.html_body =~ "/editor/security-log"

      # The platform admin's mail names the site, not the default org.
      assert to_platform.subject == subject
      assert to_platform.html_body =~ "Security events on #{site_name}"
      assert to_platform.html_body =~ "/editor/security-log"

      bells = Repo.all(Notification) |> Enum.filter(&(&1.event == :security_notice))
      assert Enum.any?(bells, &(&1.user_id == admin.id and &1.org_id == o.id))

      platform_bell =
        Enum.find(
          bells,
          &(&1.user_id == platform.id and
              &1.details["change"] == "site_security_log_retention_lowered")
        )

      assert platform_bell.title == site_name

      # The row is in the default org's console; its link is the site's own
      # security log, the URL the mail carries.
      assert platform_bell.details["console_url"] ==
               KilnCMSWeb.Plugs.ConsoleHost.org_url("/editor/security-log", o)

      assert KilnCMS.Notifications.Link.external_url(platform_bell) ==
               platform_bell.details["console_url"]

      assert to_platform.html_body =~ platform_bell.details["console_url"]
    end

    test "the site's alerts_silenced webhook carries both windows" do
      o = org("retnotice-webhook")
      admin = member_admin(o)

      CMS.create_webhook_endpoint!(
        %{url: "https://hooks.example.com/#{uniq()}", events: ["security.alerts_silenced"]},
        actor: admin,
        tenant: o.id
      )

      {:ok, _} = save(90, admin, o)
      SecurityAlerts.deliver()

      assert [delivery] =
               CMS.WebhookDelivery
               |> Repo.all()
               |> Enum.filter(&(&1.event == "security.alerts_silenced"))

      payload = delivery.payload
      data = payload["data"] || payload
      assert data["change"] == "security_log_retention_lowered"
      assert data["days"] == 90
      assert data["previous_days"] == 365
      assert data["console_url"] =~ "/editor/security-log"
    end
  end
end
