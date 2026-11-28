defmodule KilnCMS.Security.PlatformNoticeDrainTest do
  @moduledoc """
  The pre-rollback drain of pending platform notices (#3509,
  `KilnCMS.Security.PlatformNoticeDrain`): it delivers each one once, through
  the alert trigger's own action, leaves every other row alone, reports what
  it skipped or could not send by id and time only, and does not send twice
  whichever of it and the trigger gets to a notice first.

  `async: false`: alerts are turned on (`KilnCMS.Test.SecurityAlerts.enable/0`,
  an `Application.put_env`), and the trigger's jobs are drained in this
  process.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.Notifications.Notification
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Security.PlatformNoticeDrain
  alias KilnCMS.SystemActor
  alias KilnCMS.Test.SecurityAlerts

  @moduletag :capture_log

  @alert_worker KilnCMS.Security.AlertDispatch.AshOban.Worker.DeliverAlert
  @alert_scheduler KilnCMS.Security.AlertDispatch.AshOban.Scheduler.DeliverAlert

  setup do
    SecurityAlerts.enable()
    %{platform: user(), other_platform: user()}
  end

  defp user do
    Ash.Seed.seed!(Accounts.User, %{
      email: "notice-drain-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp bells, do: Repo.all(Notification)
  defp mail_jobs, do: Oban.Job |> Repo.all() |> Enum.filter(&(&1.queue == "mail"))

  defp dispatch(id), do: Enum.find(SecurityAlerts.dispatches(), &(&1["id"] == id))

  defp report(result), do: result |> PlatformNoticeDrain.report() |> Enum.join("\n")

  defp alert_jobs do
    name = inspect(@alert_worker)
    Oban.Job |> Repo.all() |> Enum.filter(&(&1.worker == name))
  end

  describe "a pending platform notice" do
    test "is delivered once to every platform admin, of either change", ctx do
      kinds = SecurityAlerts.platform_notice!("platform_kind_disabled", ctx.platform.id)
      sign_out = SecurityAlerts.platform_notice!("all_sessions_revoked_everywhere")

      result = PlatformNoticeDrain.run()

      assert result.delivered == [kinds, sign_out]
      assert result.failed == [] and result.too_old == [] and result.marked_failed == []
      assert result.already_delivered == []

      admins = MapSet.new([ctx.platform.id, ctx.other_platform.id])

      for id <- [kinds, sign_out] do
        rows = Enum.filter(bells(), &(&1.content_id == id))
        assert MapSet.new(rows, & &1.user_id) == admins
        assert Enum.all?(rows, &(&1.event == :security_notice))
      end

      assert length(bells()) == 4
      assert length(mail_jobs()) == 4

      for id <- [kinds, sign_out] do
        row = dispatch(id)
        assert %NaiveDateTime{} = row["alert_sent_at"]
        # Written with the notice, for v1.13.0's summary trigger (#3496).
        assert %NaiveDateTime{} = row["summary_sent_at"]
        assert row["failed_at"] == nil

        # Neither of v1.13.0's triggers picks it up after a rollback.
        SecurityAlerts.close_window(id)
        refute SecurityAlerts.matches?(SecurityAlerts.v1_13_deliver_alert(), id)
        refute SecurityAlerts.matches?(SecurityAlerts.v1_13_deliver_summary(), id)
      end

      output = report(result)
      assert output =~ "Platform notice #{kinds} (raised "
      assert output =~ "#{sign_out} (raised "
      assert output =~ "Platform notices: 2 delivered, 0 already delivered, 0 failed"
      assert output =~ "None is waiting: rolling back now loses no platform notice."
    end

    test "a second run delivers nothing again" do
      SecurityAlerts.platform_notice!()

      assert [_] = PlatformNoticeDrain.run().delivered
      bells = bells()

      again = PlatformNoticeDrain.run()

      assert again.delivered == [] and again.already_delivered == [] and again.failed == []
      assert bells() == bells
      assert report(again) =~ "None is waiting"
    end

    test "every other row is left alone" do
      others =
        for channel <- ~w(site platform notice), do: SecurityAlerts.insert_dispatch!(channel)

      unknown =
        SecurityAlerts.insert_dispatch!("zz_unknown_#{System.unique_integer([:positive])}")

      notice = SecurityAlerts.platform_notice!()

      result = PlatformNoticeDrain.run()

      assert result.delivered == [notice]
      assert Enum.all?(bells(), &(&1.content_id == notice))

      for id <- [unknown | others] do
        assert %{"alert_sent_at" => nil, "failed_at" => nil} = dispatch(id)
      end
    end
  end

  describe "what it does not send" do
    test "too old, marked failed and undeliverable notices are reported; the rest go" do
      old = SecurityAlerts.platform_notice!()
      SecurityAlerts.backdate!(old, "25 hours")
      failed = SecurityAlerts.platform_notice!()
      SecurityAlerts.mark_failed!(failed)
      refused = SecurityAlerts.platform_notice!()
      good = SecurityAlerts.platform_notice!()

      # The operator's grant taken away for one delivery.
      result =
        PlatformNoticeDrain.run(
          around_deliver: fn notice, deliver ->
            if notice.id == refused,
              do: SystemActor.with_override(:operator, nil, deliver),
              else: deliver.()
          end
        )

      assert result.delivered == [good]
      assert result.too_old == [old]
      assert result.marked_failed == [failed]
      assert [{^refused, kind}] = result.failed
      assert kind =~ "Ash.Error.Forbidden"

      assert Enum.all?(bells(), &(&1.content_id == good))

      for id <- [old, failed, refused], do: assert(dispatch(id)["alert_sent_at"] == nil)

      output = report(result)
      assert output =~ "#{old} (raised "
      assert output =~ "raised over a day ago; not sent"
      assert output =~ "#{failed} (raised "
      assert output =~ "marked failed earlier; not sent"
      assert output =~ "#{refused} (raised "
      assert output =~ "could not be delivered (Ash.Error.Forbidden"
      assert output =~ "1 delivered, 0 already delivered, 1 failed, 1 too old, 1 marked failed"
      assert output =~ "1 still waiting: rolling back now loses them."
    end

    test "a delivery that raises is reported, and the drain goes on" do
      # A notice whose site is gone: the delivery's read of it raises, as it
      # does to make the trigger retry.
      broken = SecurityAlerts.insert_dispatch!("platform_notice")

      Repo.query!(
        "UPDATE security_alert_dispatches SET org_id = gen_random_uuid() WHERE id = $1::text::uuid",
        [broken]
      )

      good = SecurityAlerts.platform_notice!()

      result = PlatformNoticeDrain.run()

      assert [{^broken, kind}] = result.failed
      assert kind =~ "Ash.Error."
      assert result.delivered == [good]
      assert dispatch(broken)["alert_sent_at"] == nil
      assert Enum.all?(bells(), &(&1.content_id == good))
    end

    test "a delivery that exits is reported by the exit's tag, and the drain goes on" do
      exits = SecurityAlerts.platform_notice!()
      good = SecurityAlerts.platform_notice!()

      result =
        PlatformNoticeDrain.run(
          around_deliver: fn notice, deliver ->
            if notice.id == exits,
              do: exit({:timeout, {GenServer, :call, [:mailer, "admin@example.com"]}}),
              else: deliver.()
          end
        )

      assert result.failed == [{exits, "exit (timeout)"}]
      assert result.delivered == [good]
      assert dispatch(exits)["alert_sent_at"] == nil

      output = report(result)
      assert output =~ "#{exits} (raised "
      assert output =~ "could not be delivered (exit (timeout)); left pending"
      refute output =~ "@"
    end

    test "a dry run lists what it would deliver and sends nothing" do
      id = SecurityAlerts.platform_notice!()

      result = PlatformNoticeDrain.run(dry_run: true)

      assert result.dry_run?
      assert result.delivered == [id]
      assert bells() == [] and mail_jobs() == []
      assert dispatch(id)["alert_sent_at"] == nil

      output = report(result)
      assert output =~ "#{id} (raised "
      assert output =~ "would be delivered"
      assert output =~ "Platform notices: would deliver 1,"
      assert output =~ "1 waiting: run this again without the dry run"
    end

    test "a dry run with nothing pending says so" do
      assert report(PlatformNoticeDrain.run(dry_run: true)) =~ "None is waiting"
    end

    test "the report names no recipient", ctx do
      SecurityAlerts.platform_notice!("platform_kind_disabled", ctx.platform.id)
      SecurityAlerts.platform_notice!("all_sessions_revoked_everywhere", ctx.platform.id)

      output = report(PlatformNoticeDrain.run())

      for user <- [ctx.platform, ctx.other_platform] do
        refute output =~ to_string(user.email)
        refute output =~ user.id
      end

      refute output =~ "@"
    end

    test "a read the operator is refused raises rather than reading as nothing waiting" do
      SecurityAlerts.platform_notice!()

      assert_raise Ash.Error.Forbidden, fn ->
        SystemActor.with_override(:operator, nil, fn -> PlatformNoticeDrain.run() end)
      end
    end
  end

  # A notice a moment short of a day old when the run starts, which crosses
  # the day while the run is under way.
  describe "a notice that crosses a day during the run" do
    @margin_ms 2_000

    defp nearly_a_day_old!(id) do
      SecurityAlerts.backdate!(id, "#{86_400_000 - @margin_ms} milliseconds")
    end

    test "is too old when the policy refuses it for its age" do
      id = SecurityAlerts.platform_notice!()
      nearly_a_day_old!(id)

      result =
        PlatformNoticeDrain.run(
          around_deliver: fn _notice, deliver ->
            Process.sleep(@margin_ms + 200)
            deliver.()
          end
        )

      assert result.too_old == [id]
      assert result.failed == [] and result.delivered == []
      assert dispatch(id)["alert_sent_at"] == nil
      refute report(result) =~ "still waiting"
    end

    test "is too old when its turn comes after it crossed, and is not tried" do
      first = SecurityAlerts.platform_notice!()
      second = SecurityAlerts.platform_notice!()
      nearly_a_day_old!(first)
      nearly_a_day_old!(second)

      # Both raised at the same moment, so either may come first.
      Repo.query!(
        "UPDATE security_alert_dispatches SET inserted_at = " <>
          "(SELECT inserted_at FROM security_alert_dispatches WHERE id = $1::text::uuid) " <>
          "WHERE id = $2::text::uuid",
        [first, second]
      )

      parent = self()

      result =
        PlatformNoticeDrain.run(
          around_deliver: fn notice, deliver ->
            send(parent, {:tried, notice.id})
            delivered = deliver.()
            Process.sleep(@margin_ms + 200)
            delivered
          end
        )

      assert_received {:tried, tried}
      refute_received {:tried, _}
      [other] = [first, second] -- [tried]

      assert result.delivered == [tried]
      assert result.too_old == [other]
      assert result.failed == []
    end
  end

  describe "with the alert trigger" do
    test "a notice the trigger delivered first is not pending for the drain" do
      SecurityAlerts.platform_notice!()
      SecurityAlerts.deliver()
      bells = bells()
      assert length(bells) == 2

      result = PlatformNoticeDrain.run()

      assert result.delivered == [] and result.already_delivered == []
      assert bells() == bells
    end

    test "a job queued before the drain delivered is cancelled, and sends nothing" do
      id = SecurityAlerts.platform_notice!()
      Oban.Testing.perform_job(@alert_scheduler, %{}, repo: Repo)
      assert [%{state: "available"}] = alert_jobs()

      assert PlatformNoticeDrain.run().delivered == [id]
      assert length(bells()) == 2

      Oban.drain_queue(queue: :default, with_recursion: true)

      assert [%{state: "cancelled"}] = alert_jobs()
      assert length(bells()) == 2
    end

    test "a notice the trigger delivers between the drain's read and its lock is sent once" do
      id = SecurityAlerts.platform_notice!()

      result =
        PlatformNoticeDrain.run(
          around_deliver: fn _notice, deliver ->
            SecurityAlerts.deliver()
            deliver.()
          end
        )

      assert result.delivered == []
      assert result.already_delivered == [id]
      assert length(bells()) == 2
      assert length(mail_jobs()) == 2
      assert report(result) =~ "#{id} (raised "
      assert report(result) =~ "already delivered by another run"
    end

    test "a stale record handed to the delivery sends nothing" do
      id = SecurityAlerts.platform_notice!()
      [stale] = Security.list_undelivered_platform_notices!(actor: SystemActor.new(:operator))
      assert stale.id == id and stale.alert_sent_at == nil

      SecurityAlerts.deliver()
      assert length(bells()) == 2

      assert {:ok, dispatch} =
               Security.deliver_alert_dispatch(stale, actor: SystemActor.new(:operator))

      assert Ash.Resource.get_metadata(dispatch, :already_delivered?)
      assert length(bells()) == 2
      assert length(mail_jobs()) == 2
    end
  end
end
