defmodule KilnCMS.Billing.WebhookEventPurgeTest do
  @moduledoc """
  The retention purge of recorded provider webhook events (#3303).

  A recorded event's payload carries customer emails and names. Settled rows
  (`:processed`, `:ignored`) older than the retention period are deleted;
  unsettled rows and given-up rows are kept whatever their age, for an
  operator. The purge runs as the billing system actor and fails closed: a lost
  grant raises, never "purged 0".

  `async: false`: one test sets the retention period in application env.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  @moduletag :capture_log

  import ExUnit.CaptureLog

  require Logger

  alias KilnCMS.Accounts.User
  alias KilnCMS.Billing
  alias KilnCMS.Billing.WebhookEvent
  alias KilnCMS.Billing.WebhookEventPurgeWorker

  defp uniq, do: System.unique_integer([:positive])
  defp days_ago(days), do: DateTime.add(DateTime.utc_now(), -days * 86_400, :second)

  defp event_row(attrs) do
    at = Map.get(attrs, :at, days_ago(1))

    Ash.Seed.seed!(
      WebhookEvent,
      Map.merge(
        %{
          provider: :stripe,
          provider_event_id: "evt_#{uniq()}",
          type: "customer.subscription.updated",
          payload: %{"data" => %{"object" => %{"customer_email" => "member@example.com"}}},
          status: :processed,
          redrive_count: 0,
          inserted_at: at,
          updated_at: at
        },
        Map.delete(attrs, :at)
      )
    )
  end

  defp user(role) do
    Ash.Seed.seed!(User, %{
      email: "purge-#{role}-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp exists?(row), do: match?({:ok, _}, Billing.get_webhook_event(row.id, authorize?: false))

  defp with_retention(days, fun) do
    previous = Application.fetch_env(:kiln_cms, :billing_webhook_event_retention_days)

    if days,
      do: Application.put_env(:kiln_cms, :billing_webhook_event_retention_days, days),
      else: Application.delete_env(:kiln_cms, :billing_webhook_event_retention_days)

    try do
      fun.()
    after
      case previous do
        {:ok, value} ->
          Application.put_env(:kiln_cms, :billing_webhook_event_retention_days, value)

        :error ->
          Application.delete_env(:kiln_cms, :billing_webhook_event_retention_days)
      end
    end
  end

  test "the retention period defaults to 30 days" do
    assert WebhookEvent.default_retention_days() == 30

    with_retention(nil, fn -> assert WebhookEvent.retention_days() == 30 end)
  end

  describe "purge_webhook_events/1" do
    test "deletes processed and ignored rows older than the retention period" do
      processed = event_row(%{status: :processed, at: days_ago(31)})
      ignored = event_row(%{status: :ignored, at: days_ago(90)})

      assert {:ok, 2} = Billing.purge_webhook_events()

      refute exists?(processed)
      refute exists?(ignored)
    end

    test "keeps settled rows inside the period: the boundary" do
      inside = event_row(%{status: :processed, at: days_ago(29)})
      just_inside = event_row(%{status: :ignored, at: DateTime.add(days_ago(30), 120, :second)})
      just_past = event_row(%{status: :processed, at: DateTime.add(days_ago(30), -120, :second)})

      assert {:ok, 1} = Billing.purge_webhook_events()

      assert exists?(inside)
      assert exists?(just_inside)
      refute exists?(just_past)
    end

    test "follows the configured period" do
      row = event_row(%{status: :processed, at: days_ago(8)})

      with_retention(30, fn -> assert {:ok, 0} = Billing.purge_webhook_events() end)
      assert exists?(row)

      with_retention(7, fn -> assert {:ok, 1} = Billing.purge_webhook_events() end)
      refute exists?(row)
    end

    test "keeps unsettled and given-up rows whatever their age" do
      old = days_ago(400)

      kept =
        [
          event_row(%{status: :received, at: old}),
          event_row(%{status: :processing, at: old}),
          event_row(%{status: :failed, at: old}),
          event_row(%{status: :failed, gave_up_at: days_ago(399), at: old}),
          event_row(%{status: :received, gave_up_at: days_ago(399), at: old})
        ]

      assert {:ok, 0} = Billing.purge_webhook_events()

      assert Enum.all?(kept, &exists?/1)
    end

    test "pages through a backlog larger than one chunk" do
      rows = for _ <- 1..5, do: event_row(%{status: :processed, at: days_ago(60)})
      young = event_row(%{status: :processed, at: days_ago(1)})

      assert {:ok, 5} = Billing.purge_webhook_events(chunk_size: 2)

      refute Enum.any?(rows, &exists?/1)
      assert exists?(young)
    end

    test "takes an explicit cutoff" do
      row = event_row(%{status: :processed, at: days_ago(2)})

      assert {:ok, 1} = Billing.purge_webhook_events(before: days_ago(1))
      refute exists?(row)
    end

    test "fails closed: a lost grant raises instead of purging nothing" do
      row = event_row(%{status: :processed, at: days_ago(60)})

      for actor <- [nil, user(:admin), KilnCMS.SystemActor.new(:accounts)] do
        assert_raise Ash.Error.Forbidden, fn ->
          Billing.with_actor(actor, fn -> Billing.purge_webhook_events() end)
        end
      end

      assert exists?(row)
    end
  end

  describe "the :purge action" do
    test "is closed to every person, platform admin included" do
      for role <- [:admin, :editor, :viewer] do
        row = event_row(%{status: :processed, at: days_ago(60)})

        assert {:error, %Ash.Error.Forbidden{}} =
                 Billing.purge_webhook_event(row, actor: user(role))

        assert {:error, %Ash.Error.Forbidden{}} =
                 Billing.destroy_webhook_event(row, actor: user(role))

        assert exists?(row)
      end
    end

    test "the system actor may purge a settled row but not plain-destroy one" do
      row = event_row(%{status: :processed, at: days_ago(60)})

      assert {:error, %Ash.Error.Forbidden{}} =
               Billing.destroy_webhook_event(row, actor: Billing.system())

      assert exists?(row)

      assert :ok = Billing.purge_webhook_event(row, actor: Billing.system())
      refute exists?(row)
    end

    test "a direct call on an unsettled row deletes nothing" do
      row = event_row(%{status: :failed, at: days_ago(60)})

      assert {:error, _stale} = Billing.purge_webhook_event(row, actor: Billing.system())
      assert exists?(row)
    end

    test "another subsystem's system actor may not purge" do
      row = event_row(%{status: :processed, at: days_ago(60)})

      assert {:error, %Ash.Error.Forbidden{}} =
               Billing.purge_webhook_event(row, actor: KilnCMS.SystemActor.new(:accounts))

      assert exists?(row)
    end
  end

  describe "WebhookEventPurgeWorker" do
    test "purges and logs the count" do
      row = event_row(%{status: :ignored, at: days_ago(45)})

      # The suite logs at :warning; the count is an info line.
      previous = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous) end)

      log =
        capture_log([level: :info], fn ->
          assert :ok = perform_job(WebhookEventPurgeWorker, %{})
        end)

      refute exists?(row)
      assert log =~ "purged 1 webhook events past retention"
    end

    test "runs on its own queue, which a previous release's node does not poll" do
      assert WebhookEventPurgeWorker.__opts__()[:queue] == :billing_maintenance
      assert Application.fetch_env!(:kiln_cms, Oban)[:queues][:billing_maintenance] == 1
    end

    test "is on the crontab daily by default" do
      assert Application.fetch_env!(:kiln_cms, :billing_webhook_purge_cron) == "50 3 * * *"
    end
  end
end
