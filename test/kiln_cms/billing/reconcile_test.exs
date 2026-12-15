defmodule KilnCMS.Billing.ReconcileTest do
  @moduledoc """
  The reconcile sweep for memberships whose provider events were lost (#3304):
  `KilnCMS.Billing.ReconcileWorker` and `KilnCMS.Billing.Subscriptions.reconcile/1`.

  A row is stale when it is `:active` or `:past_due` with a subscription and
  its period ended more than a day ago. The sweep retrieves the subscription
  from the provider (`KilnCMS.StubBillingProvider`) and applies its state
  through the normal path, stamped with the retrieval time. A 404 and a
  transient error change nothing; the sweep is bounded and fails closed.

  `async: false`: the provider double is selected through application env.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  @moduletag :capture_log

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.Billing
  alias KilnCMS.Billing.Membership
  alias KilnCMS.Billing.ReconcileWorker
  alias KilnCMS.Billing.Subscriptions
  alias KilnCMS.CMS.Audiences
  alias KilnCMS.StubBillingProvider

  @gated hd(Audiences.gated())

  defp uniq, do: System.unique_integer([:positive])
  defp org_id, do: Accounts.default_org_id()
  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours * 3600, :second)
  defp minutes_ago(minutes), do: DateTime.add(DateTime.utc_now(), -minutes * 60, :second)

  setup do
    previous = Application.get_env(:kiln_cms, KilnCMS.Billing, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Billing,
      Keyword.put(previous, :provider, StubBillingProvider)
    )

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Billing, previous)
      Application.delete_env(:kiln_cms, :stub_billing_provider)
    end)

    :ok
  end

  defp configure_billing do
    settings = Billing.ensure_settings!()

    {:ok, settings} =
      Billing.store_billing_secret(settings, :secret_key, "sk_test_abc", authorize?: false)

    {:ok, _settings} =
      Billing.store_billing_secret(settings, :webhook_secret, "whsec_abc", authorize?: false)

    :ok
  end

  defp user do
    Ash.Seed.seed!(User, %{
      email: "reconcile-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :viewer
    })
  end

  defp tier do
    Ash.Seed.seed!(Billing.MembershipTier, %{
      org_id: org_id(),
      name: "Tier #{uniq()}",
      slug: "reconcile-tier-#{uniq()}",
      audience: @gated,
      provider_price_id: "price_#{uniq()}"
    })
  end

  # A paying row whose period ended `period_ended_hours` ago with no update.
  defp stale_member(attrs \\ %{}) do
    {period_ended_hours, attrs} = Map.pop(attrs, :period_ended_hours, 48)

    Ash.Seed.seed!(
      Membership,
      Map.merge(
        %{
          org_id: org_id(),
          user_id: user().id,
          tier_id: tier().id,
          status: :active,
          provider_subscription_id: "sub_#{uniq()}",
          provider_customer_id: "cus_stub",
          current_period_end: DateTime.truncate(hours_ago(period_ended_hours), :second),
          cancel_at_period_end: false,
          last_provider_event_at: DateTime.truncate(hours_ago(period_ended_hours + 720), :second),
          activated_at: hours_ago(2000)
        },
        attrs
      )
    )
  end

  defp reload(m), do: Billing.get_membership!(m.id, authorize?: false, tenant: m.org_id)

  defp trail(m) do
    Billing.membership_events!(m.id, actor: Billing.system(), tenant: m.org_id)
  end

  defp attach_telemetry do
    ref = make_ref()
    test = self()

    :telemetry.attach(
      "billing-reconcile-#{inspect(ref)}",
      [:kiln_cms, :billing, :reconcile],
      fn _event, measurements, _metadata, _config -> send(test, {:reconcile, measurements}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("billing-reconcile-#{inspect(ref)}") end)
  end

  describe "Subscriptions.reconcile/1" do
    setup do
      configure_billing()
    end

    test "a missed renewal moves the period on, stamped with the retrieval time" do
      m = stale_member()
      new_end = DateTime.utc_now() |> DateTime.add(29, :day) |> DateTime.truncate(:second)

      StubBillingProvider.put(
        :subscription,
        StubBillingProvider.subscription(m.provider_subscription_id, "active", %{
          "current_period_end" => DateTime.to_unix(new_end)
        })
      )

      before = DateTime.truncate(DateTime.utc_now(), :second)
      assert {:ok, _} = Subscriptions.reconcile(m)

      reloaded = reload(m)
      assert reloaded.status == :active
      assert DateTime.compare(reloaded.current_period_end, new_end) == :eq
      # Retrieval time, never an old event's `created`.
      assert DateTime.compare(reloaded.last_provider_event_at, before) in [:eq, :gt]
      assert DateTime.diff(DateTime.utc_now(), reloaded.last_provider_event_at) < 5

      assert [event] = trail(m)
      assert event.kind == :renewed
      assert event.provider_event_id == nil
      assert event.metadata == %{"source" => "reconcile"}
    end

    test "a lost cancellation cancels the row and revokes" do
      m = stale_member()

      StubBillingProvider.put(
        :subscription,
        StubBillingProvider.subscription(m.provider_subscription_id, "canceled")
      )

      assert {:ok, _} = Subscriptions.reconcile(m)

      reloaded = reload(m)
      assert reloaded.status == :canceled
      refute Membership.entitling?(reloaded.status)
      assert reloaded.canceled_at
      assert [%{kind: :canceled, metadata: %{"source" => "reconcile"}}] = trail(m)
    end

    # A cancellation the webhook worker applied while the provider call was in
    # flight must win: the reconcile is ordered as of the retrieval, so the
    # guard under the row lock ignores it rather than reviving the member.
    test "a cancellation applied during the provider call is not undone" do
      m = stale_member()

      StubBillingProvider.put(
        :subscription,
        StubBillingProvider.subscription(m.provider_subscription_id, "active")
      )

      # The webhook's write, committed after the sweep read `m`.
      Ash.Seed.update!(m, %{
        status: :canceled,
        canceled_at: DateTime.utc_now(),
        last_provider_event_at:
          DateTime.utc_now() |> DateTime.add(1, :second) |> DateTime.truncate(:second)
      })

      assert {:ignored, :out_of_order} = Subscriptions.reconcile(m)
      assert reload(m).status == :canceled
      assert trail(m) == []
    end

    test "a provider that reports what the row holds writes nothing" do
      m = stale_member()

      StubBillingProvider.put(
        :subscription,
        StubBillingProvider.subscription(m.provider_subscription_id, "active", %{
          "current_period_end" => DateTime.to_unix(m.current_period_end)
        })
      )

      assert {:unchanged, _} = Subscriptions.reconcile(m)

      reloaded = reload(m)
      assert reloaded.last_provider_event_at == m.last_provider_event_at
      assert trail(m) == []
    end

    test "an unknown subscription (404) changes nothing" do
      m = stale_member()
      StubBillingProvider.put(:subscription, {:error, {:http_status, 404, %{}}})

      assert {:ignored, :subscription_not_found} = Subscriptions.reconcile(m)
      assert reload(m).status == :active
      assert trail(m) == []
    end

    test "a transient error changes nothing and is an error to retry" do
      m = stale_member()
      StubBillingProvider.put(:subscription, {:error, :timeout})

      assert {:error, :timeout} = Subscriptions.reconcile(m)
      assert reload(m).status == :active
      assert trail(m) == []
    end

    test "an unknown provider status changes nothing" do
      m = stale_member()

      StubBillingProvider.put(
        :subscription,
        StubBillingProvider.subscription(m.provider_subscription_id, "some_new_status")
      )

      assert {:ignored, :unknown_status} = Subscriptions.reconcile(m)
      assert reload(m).status == :active
    end
  end

  describe "ReconcileWorker" do
    test "is a no-op until billing is configured" do
      m = stale_member()
      StubBillingProvider.put(:subscription, {:raise, "the provider must not be dialed"})

      assert :ok = perform_job(ReconcileWorker, %{})
      assert reload(m).status == :active
    end

    test "reconciles stale rows and reports the counts" do
      configure_billing()
      attach_telemetry()
      m = stale_member()

      StubBillingProvider.put(
        :subscription,
        StubBillingProvider.subscription(m.provider_subscription_id, "canceled")
      )

      assert :ok = perform_job(ReconcileWorker, %{})

      assert reload(m).status == :canceled
      assert_received {:reconcile, %{checked: 1, changed: 1, failed: 0}}
    end

    test "leaves rows inside the grace day, recently stamped, comped or not paying" do
      configure_billing()
      StubBillingProvider.put(:subscription, {:raise, "the provider must not be dialed"})

      inside_grace = stale_member(%{period_ended_hours: ReconcileWorker.grace_hours() - 2})

      recently_stamped =
        stale_member(%{last_provider_event_at: DateTime.truncate(minutes_ago(30), :second)})

      comped = stale_member(%{status: :comped})
      canceled = stale_member(%{status: :canceled})
      no_subscription = stale_member(%{provider_subscription_id: nil})

      assert %{checked: 0} = ReconcileWorker.run()

      for m <- [inside_grace, recently_stamped, comped, canceled, no_subscription] do
        assert reload(m).status == m.status
      end
    end

    test "a row stamped longer ago than one cadence is checked again" do
      configure_billing()

      m =
        stale_member(%{
          last_provider_event_at:
            DateTime.truncate(minutes_ago(ReconcileWorker.recheck_after_minutes() + 60), :second)
        })

      StubBillingProvider.put(
        :subscription,
        StubBillingProvider.subscription(m.provider_subscription_id, "canceled")
      )

      assert %{checked: 1, changed: 1} = ReconcileWorker.run()
    end

    test "is bounded per org, oldest period end first" do
      configure_billing()
      StubBillingProvider.put(:subscription, {:error, {:http_status, 404, %{}}})

      newest = stale_member(%{period_ended_hours: 30})
      oldest = stale_member(%{period_ended_hours: 300})
      middle = stale_member(%{period_ended_hours: 100})

      # Each 404 logs its membership id, so the log says which rows were taken.
      log =
        capture_log(fn ->
          assert %{checked: 2, ignored: 2} = ReconcileWorker.run(per_org: 2)
        end)

      assert log =~ oldest.id
      assert log =~ middle.id
      refute log =~ newest.id
    end

    test "a 404 is a warning and changes nothing" do
      configure_billing()
      m = stale_member()
      StubBillingProvider.put(:subscription, {:error, {:http_status, 404, %{}}})

      log = capture_log(fn -> assert %{ignored: 1, changed: 0} = ReconcileWorker.run() end)

      assert log =~ "does not know subscription"
      assert log =~ m.provider_subscription_id
      assert reload(m).status == :active
    end

    test "a transient error leaves the row, counts it failed, and the job succeeds" do
      configure_billing()
      m = stale_member()
      StubBillingProvider.put(:subscription, {:error, :timeout})

      assert %{failed: 1} = ReconcileWorker.run()
      assert reload(m).status == :active

      # Retried next run: nothing marked it.
      assert %{checked: 1, failed: 1} = ReconcileWorker.run()
    end

    test "an exception on one row does not stop the others" do
      configure_billing()
      stale_member(%{period_ended_hours: 300})
      stale_member(%{period_ended_hours: 200})
      StubBillingProvider.put(:subscription, {:raise, "boom"})

      assert %{checked: 2, failed: 2} = ReconcileWorker.run()
    end

    test "stops at the time budget" do
      configure_billing()
      stale_member()
      StubBillingProvider.put(:subscription, {:error, :timeout})

      assert %{checked: 0} = ReconcileWorker.run(budget_ms: -1)
    end

    test "fails closed: a lost grant raises instead of reporting checked 0" do
      configure_billing()
      m = stale_member()

      for actor <- [nil, KilnCMS.SystemActor.new(:governance)] do
        assert_raise RuntimeError, ~r/billing reconcile incomplete/, fn ->
          Billing.with_actor(actor, fn -> ReconcileWorker.run() end)
        end
      end

      assert reload(m).status == :active
    end

    test "runs on its own queue, unique, hourly by default" do
      assert ReconcileWorker.__opts__()[:queue] == :billing_maintenance
      assert ReconcileWorker.__opts__()[:unique][:period] == :infinity
      assert :executing in ReconcileWorker.__opts__()[:unique][:states]
      assert Application.fetch_env!(:kiln_cms, :billing_reconcile_cron) == "25 * * * *"
    end
  end
end
