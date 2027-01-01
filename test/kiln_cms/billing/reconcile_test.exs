defmodule KilnCMS.Billing.ReconcileTest do
  @moduledoc """
  The reconcile sweep for memberships whose provider events were lost (#3304):
  `KilnCMS.Billing.ReconcileWorker` and `KilnCMS.Billing.Subscriptions.reconcile/1`.

  A row is stale when it is `:active` or `:past_due` with a subscription and
  its period ended more than a day ago, or it has no stored period end, or it
  is still `:incomplete`, and nothing happened to it for a day (#3878). The
  sweep retrieves the subscription from the provider
  (`KilnCMS.StubBillingProvider`) and applies its state through the normal
  path, stamped with the retrieval time. A 404 and a transient error change
  nothing; the sweep is bounded, takes turns between rows and fails closed.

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

  defp tier(org_id) do
    Ash.Seed.seed!(Billing.MembershipTier, %{
      org_id: org_id,
      name: "Tier #{uniq()}",
      slug: "reconcile-tier-#{uniq()}",
      audience: @gated,
      provider_price_id: "price_#{uniq()}"
    })
  end

  # A paying row whose period ended `period_ended_hours` ago with no update.
  defp stale_member(attrs \\ %{}) do
    org_id = Map.get(attrs, :org_id, org_id())
    {period_ended_hours, attrs} = Map.pop(attrs, :period_ended_hours, 48)

    Ash.Seed.seed!(
      Membership,
      Map.merge(
        %{
          org_id: org_id,
          user_id: user().id,
          tier_id: tier(org_id).id,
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

  defp other_org do
    Ash.Seed.seed!(Accounts.Organization, %{
      name: "Org #{uniq()}",
      slug: "reconcile-org-#{uniq()}"
    }).id
  end

  # Sweep these orgs, in this order.
  defp only(org_ids), do: fn _all -> org_ids end

  # Every id the provider is asked about is sent to the test.
  defp answer_with(fun) do
    test = self()

    StubBillingProvider.put(:subscription, fn id ->
      send(test, {:asked, id})
      fun.(id)
    end)
  end

  defp asked(acc \\ []) do
    receive do
      {:asked, id} -> asked([id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp erased_member do
    m = stale_member()

    User
    |> Ash.get!(m.user_id, authorize?: false)
    |> Ash.Seed.update!(%{anonymized_at: DateTime.utc_now()})

    m
  end

  defp in_hours(hours), do: hours_ago(-hours)

  # The provider's answer about every subscription, whatever its id.
  defp answer(status, overrides \\ %{}) do
    StubBillingProvider.put(:subscription, fn id ->
      {:ok, StubBillingProvider.subscription(id, status, overrides)}
    end)
  end

  defp not_found, do: StubBillingProvider.put(:subscription, {:error, {:http_status, 404, %{}}})

  defp run_log(opts \\ []) do
    {counts, log} = with_log(fn -> ReconcileWorker.run(opts) end)
    {counts, String.split(log, "\n") |> Enum.filter(&(&1 =~ "[warning]"))}
  end

  defp audiences_of(user_id), do: Ash.get!(User, user_id, authorize?: false).audiences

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
      finished = DateTime.utc_now()

      reloaded = reload(m)
      assert reloaded.status == :active
      assert DateTime.compare(reloaded.current_period_end, new_end) == :eq
      # Retrieval time, never an old event's `created`.
      assert DateTime.compare(reloaded.last_provider_event_at, before) in [:eq, :gt]
      assert DateTime.compare(reloaded.last_provider_event_at, finished) in [:lt, :eq]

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

      log =
        capture_log(fn ->
          assert {:ignored, {:unknown_status, "some_new_status"}} = Subscriptions.reconcile(m)
        end)

      # The sweep decides what to log, not this.
      refute log =~ "some_new_status"
      assert reload(m).status == :active
    end

    # Erasure cancels a membership and drops its subscription, so this row is
    # one it missed. The transition is a no-op that succeeds; not a repair.
    test "an erased account's row is ignored, not changed" do
      m = erased_member()
      answer("canceled")

      assert {:ignored, :erased_account} = Subscriptions.reconcile(m)
      assert reload(m).status == :active
      assert trail(m) == []
    end
  end

  # Set up but unreadable is reported; never set up is not (#3992).
  describe "a sweep whose credentials can't be read" do
    @api_key "sk_test_3992_secret"
    @signing_secret "whsec_3992_secret"

    setup do
      ReconcileWorker.rearm_unreadable_warning()
      on_exit(&ReconcileWorker.rearm_unreadable_warning/0)
      StubBillingProvider.put(:subscription, {:raise, "the provider must not be dialed"})
    end

    defp store(secret, value) do
      {:ok, settings} =
        Billing.store_billing_secret(Billing.ensure_settings!(), secret, value, authorize?: false)

      settings
    end

    defp point(secret, provider, config) do
      {:ok, settings} =
        Billing.configure_billing_key_source(
          Billing.ensure_settings!(),
          secret,
          provider,
          config,
          authorize?: false
        )

      settings
    end

    # As after a SECRET_KEY_BASE change without the re-encryption step.
    defp orphan(secret, value) do
      {_provider, _config, encrypted} = Billing.Settings.fields(secret)
      ciphertext = KilnCMS.Keys.Vault.encrypt(value, String.duplicate("another base", 8))

      Ash.Seed.update!(store(secret, value), %{encrypted => ciphertext})
    end

    defp from_env(secret, value) do
      var = "KILN_TEST_BILLING_#{uniq()}"
      System.put_env(var, value)
      on_exit(fn -> System.delete_env(var) end)
      point(secret, :env, %{"var" => var})
      var
    end

    defp from_file(secret, value, tmp_dir) do
      path = Path.join(tmp_dir, "secret-#{uniq()}")
      File.write!(path, value)
      point(secret, :file, %{"path" => path})
      path
    end

    # The sweep's own lines: other processes may log meanwhile.
    defp sweep_log do
      log = capture_log(fn -> assert :ok = perform_job(ReconcileWorker, %{}) end)

      refute log =~ @api_key
      refute log =~ @signing_secret

      log
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ "billing reconcile"))
      |> Enum.join("\n")
    end

    test "is silent when billing was never set up" do
      refute Billing.get_settings()
      assert sweep_log() == ""
      assert Billing.unreadable_secrets() == []
    end

    test "is silent on the empty row the console creates" do
      Billing.ensure_settings!()
      assert sweep_log() == ""
    end

    test "is silent after a disconnect, also from an unreadable key" do
      settings = orphan(:secret_key, @api_key)
      assert sweep_log() =~ "can't be read"

      Billing.clear_billing_credentials!(settings, authorize?: false)
      assert sweep_log() == ""
    end

    test "is silent when the other secret is merely missing" do
      store(:secret_key, @api_key)
      refute Billing.configured?()
      assert sweep_log() == ""
    end

    test "reports a stored key that can't be decrypted, and sweeps nothing" do
      attach_telemetry()
      m = stale_member()
      store(:webhook_secret, @signing_secret)
      orphan(:secret_key, @api_key)

      log = sweep_log()

      assert log =~ "[warning]"
      assert log =~ "the API key can't be read"
      assert log =~ "SECRET_KEY_BASE"
      refute log =~ "webhook signing secret"
      assert reload(m).reconcile_checked_at == nil
      refute_received {:reconcile, _counts}
    end

    test "reports an environment variable that was removed" do
      store(:secret_key, @api_key)
      var = from_env(:webhook_secret, @signing_secret)
      System.delete_env(var)

      log = sweep_log()

      assert log =~ "the webhook signing secret can't be read"
      assert log =~ "environment variable #{var} is not set"
      refute log =~ "API key"
    end

    test "reports a blank environment variable as empty" do
      store(:webhook_secret, @signing_secret)
      System.put_env(from_env(:secret_key, @api_key), "  ")

      assert sweep_log() =~
               "the API key can't be read (the configured source exists but is empty)"
    end

    @tag :tmp_dir
    test "reports a file that is gone, then one that is blank", %{tmp_dir: tmp_dir} do
      store(:webhook_secret, @signing_secret)
      path = from_file(:secret_key, @api_key, tmp_dir)

      File.rm!(path)
      assert sweep_log() =~ "the API key can't be read (cannot read #{path} (enoent))"

      # Another reason, so it is reported at once.
      File.write!(path, "\n")

      assert sweep_log() =~
               "the API key can't be read (the configured source exists but is empty)"
    end

    test "names both secrets in one line, and reports one whose twin is missing" do
      orphan(:secret_key, @api_key)
      assert sweep_log() =~ "the API key can't be read"

      orphan(:webhook_secret, @signing_secret)
      log = sweep_log()
      assert log =~ "the API key can't be read"
      assert log =~ "the webhook signing secret can't be read"
      assert length(String.split(log, "billing reconcile:")) == 2
    end

    test "stays quiet while the reason stands, and warns again after a day" do
      orphan(:secret_key, @api_key)
      now = System.monotonic_time(:millisecond)
      warn = fn at -> capture_log(fn -> ReconcileWorker.warn_unreadable(at) end) end

      assert warn.(now) =~ "can't be read"
      assert sweep_log() == ""
      refute warn.(now + :timer.hours(24) - 1) =~ "can't be read"
      assert warn.(now + :timer.hours(24)) =~ "can't be read"
      refute warn.(now + :timer.hours(25)) =~ "can't be read"
    end

    test "a recovery re-arms the warning for the same reason" do
      store(:webhook_secret, @signing_secret)
      var = from_env(:secret_key, @api_key)

      System.delete_env(var)
      assert sweep_log() =~ "can't be read"
      assert sweep_log() == ""

      System.put_env(var, @api_key)
      refute sweep_log() =~ "can't be read"

      System.delete_env(var)
      assert sweep_log() =~ "can't be read"
    end
  end

  describe "ReconcileWorker" do
    test "is a no-op until billing is configured" do
      m = stale_member()
      StubBillingProvider.put(:subscription, {:raise, "the provider must not be dialed"})

      assert :ok = perform_job(ReconcileWorker, %{})
      assert reload(m).status == :active
    end

    test "a readable key sweeps, without a credential warning" do
      configure_billing()
      attach_telemetry()

      log = capture_log(fn -> assert :ok = perform_job(ReconcileWorker, %{}) end)

      refute log =~ "can't be read"
      assert_received {:reconcile, %{checked: 0}}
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

      # Asked again by the next hourly run, not by one right after.
      assert %{checked: 0} = ReconcileWorker.run()
      assert %{checked: 1, failed: 1} = ReconcileWorker.run(now: in_hours(1))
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

    # The read is granted to more subsystems than the mark. An unmarked row is
    # taken first again, so a mark that cannot be saved must not be quiet.
    test "a check that cannot be marked fails the job" do
      configure_billing()
      m = stale_member()
      not_found()

      log =
        capture_log(fn ->
          assert_raise RuntimeError, ~r/billing reconcile incomplete/, fn ->
            Billing.with_actor(KilnCMS.SystemActor.new(:newsletter), fn ->
              ReconcileWorker.run()
            end)
          end
        end)

      assert log =~ "the check of membership #{m.id} was not saved"
    end

    test "a raise while sweeping one org leaves the others swept, and the run reported" do
      configure_billing()
      attach_telemetry()
      m = stale_member()
      answer("canceled")

      assert_raise RuntimeError, ~r/incomplete for orgs \["not-an-org"\]/, fn ->
        ReconcileWorker.run(order: only(["not-an-org", org_id()]))
      end

      assert reload(m).status == :canceled
      assert_received {:reconcile, %{checked: 1, changed: 1}}
    end

    # As a pool timeout would: the write raises instead of answering an error.
    test "a raise while marking a row leaves the other orgs swept, and the run reported" do
      configure_billing()
      attach_telemetry()
      broken = stale_member()
      m = stale_member(%{org_id: other_org()})
      repo = KilnCMS.Repo.get_dynamic_repo()

      StubBillingProvider.put(:subscription, fn id ->
        if id == broken.provider_subscription_id do
          KilnCMS.Repo.put_dynamic_repo(:no_such_repo)
          {:error, {:http_status, 404, %{}}}
        else
          {:ok, StubBillingProvider.subscription(id, "canceled")}
        end
      end)

      # The database is back by the time the next org's turn comes.
      order = fn _all ->
        Stream.each([broken.org_id, m.org_id], fn _ -> KilnCMS.Repo.put_dynamic_repo(repo) end)
      end

      log =
        capture_log(fn ->
          assert_raise RuntimeError, ~r/incomplete for orgs \["#{broken.org_id}"\]/, fn ->
            ReconcileWorker.run(order: order)
          end
        end)

      assert log =~ "the check of membership #{broken.id} was not saved"
      assert log =~ "billing reconcile: checked 2, changed 1"
      assert_received {:reconcile, %{checked: 2, changed: 1, ignored: 1}}
      assert reload(m).status == :canceled
      assert reload(broken).reconcile_checked_at == nil
    end

    test "runs on its own queue, unique, hourly by default" do
      assert ReconcileWorker.__opts__()[:queue] == :billing_maintenance
      assert ReconcileWorker.__opts__()[:unique][:period] == :infinity
      assert :executing in ReconcileWorker.__opts__()[:unique][:states]
      assert Application.fetch_env!(:kiln_cms, :billing_reconcile_cron) == "25 * * * *"
    end
  end

  # Rows the provider keeps answering the same way for used to be the oldest,
  # so taken first, on every run (#3878).
  describe "taking turns" do
    setup do
      configure_billing()
    end

    test "rows nobody can repair do not starve one that can be" do
      per_org = 2

      stuck =
        for n <- 1..5,
            do: stale_member(%{period_ended_hours: 1000 + n, last_provider_event_at: nil})

      repairable = stale_member(%{last_provider_event_at: nil})

      StubBillingProvider.put(:subscription, fn id ->
        if id == repairable.provider_subscription_id,
          do: {:ok, StubBillingProvider.subscription(id, "canceled")},
          else: {:error, {:http_status, 404, %{}}}
      end)

      # Six rows, two a run.
      runs = ceil((length(stuck) + 1) / per_org)
      for hour <- 0..(runs - 1), do: ReconcileWorker.run(now: in_hours(hour), per_org: per_org)

      assert reload(repairable).status == :canceled
      for m <- stuck, do: assert(reload(m).status == :active)
    end

    test "the row checked longest ago is taken first, after those never checked" do
      test = self()

      StubBillingProvider.put(:subscription, fn id ->
        send(test, {:asked, id})
        {:error, {:http_status, 404, %{}}}
      end)

      recent = stale_member(%{period_ended_hours: 900, reconcile_checked_at: hours_ago(8)})
      earlier = stale_member(%{period_ended_hours: 100, reconcile_checked_at: hours_ago(9)})
      never = stale_member(%{period_ended_hours: 50})

      assert %{checked: 3} = ReconcileWorker.run()

      asked = for _ <- 1..3, do: assert_received({:asked, _id}) |> elem(1)
      assert asked == Enum.map([never, earlier, recent], & &1.provider_subscription_id)
    end

    test "every answer marks the row and leaves updated_at alone" do
      now = DateTime.utc_now()

      answers = [
        {"unchanged", :same},
        {"subscription_not_found", {:error, {:http_status, 404, %{}}}},
        {"unknown_status", :unknown},
        {"failed", {:error, :timeout}},
        {"failed", {:error, {:http_status, 400, %{}}}},
        {"failed", {:raise, "boom"}}
      ]

      for {outcome, response} <- answers do
        m = stale_member(%{updated_at: hours_ago(500)})

        StubBillingProvider.put(
          :subscription,
          case response do
            :same ->
              StubBillingProvider.subscription(m.provider_subscription_id, "active", %{
                "current_period_end" => DateTime.to_unix(m.current_period_end)
              })

            :unknown ->
              StubBillingProvider.subscription(m.provider_subscription_id, "some_new_status")

            other ->
              other
          end
        )

        assert %{checked: 1} = ReconcileWorker.run(now: now)

        reloaded = reload(m)
        assert reloaded.reconcile_outcome == outcome
        assert reloaded.reconcile_checked_at == now
        assert reloaded.updated_at == m.updated_at
        assert reloaded.last_provider_event_at == m.last_provider_event_at
        assert trail(m) == []
      end
    end

    test "a changed and an erased row are marked too" do
      now = DateTime.utc_now()
      changed = stale_member()
      erased = erased_member()
      answer("canceled")

      assert %{checked: 2, changed: 1, ignored: 1} = ReconcileWorker.run(now: now)

      assert %{reconcile_outcome: "changed", reconcile_checked_at: ^now} = reload(changed)
      assert %{reconcile_outcome: "erased_account", reconcile_checked_at: ^now} = reload(erased)
    end

    test "a row the run did not reach is not marked" do
      m = stale_member()
      ReconcileWorker.run(budget_ms: -1)
      assert reload(m).reconcile_checked_at == nil
    end

    test "a settled answer stands for hours, with slack for a run that starts early" do
      stale_member()
      not_found()
      wait = ReconcileWorker.settled_recheck_hours()

      assert %{checked: 1} = ReconcileWorker.run()
      assert %{checked: 0} = ReconcileWorker.run(now: in_hours(wait - 1))

      early = DateTime.add(in_hours(wait), -2, :minute)
      assert %{checked: 1} = ReconcileWorker.run(now: early)
    end

    test "due rows over the limit are counted as the backlog" do
      attach_telemetry()
      for _ <- 1..3, do: stale_member()
      not_found()

      assert %{checked: 2, backlog: 1} = ReconcileWorker.run(per_org: 2)
      assert_received {:reconcile, %{backlog: 1}}
      assert %{checked: 1, backlog: 0} = ReconcileWorker.run(per_org: 2)
    end

    # The mark is written from the row as the sweep read it.
    test "a mark does not undo a webhook that landed meanwhile" do
      m = stale_member()
      stamp = DateTime.truncate(DateTime.utc_now(), :second)
      Ash.Seed.update!(m, %{status: :canceled, last_provider_event_at: stamp})

      Billing.record_reconcile_check!(
        m,
        %{reconcile_checked_at: DateTime.utc_now(), reconcile_outcome: "failed"},
        actor: Billing.system(),
        tenant: m.org_id
      )

      reloaded = reload(m)
      assert reloaded.status == :canceled
      assert DateTime.compare(reloaded.last_provider_event_at, stamp) == :eq
    end
  end

  describe "an early stop" do
    setup do
      configure_billing()
    end

    test "refused credentials end the run at the first row, with one warning" do
      rows = for _ <- 1..4, do: stale_member()
      StubBillingProvider.put(:subscription, {:error, {:http_status, 401, %{}}})

      {counts, warnings} = run_log()

      assert %{checked: 1, failed: 1} = counts
      assert [stopped, summary] = warnings
      assert stopped =~ "stopped early"
      assert stopped =~ "rejected these credentials"
      assert summary =~ "checked 1"

      assert Enum.count(rows, &reload(&1).reconcile_checked_at) == 1
    end

    test "three outages in a row in one org end its turn, not the run" do
      for _ <- 1..5, do: stale_member()

      reasons = [
        :timeout,
        %Req.TransportError{reason: :econnrefused},
        {:http_status, 503, %{}},
        {:http_status, 403, %{}}
      ]

      for {reason, day} <- Enum.with_index(reasons) do
        StubBillingProvider.put(:subscription, {:error, reason})
        {counts, warnings} = run_log(now: in_hours(24 * day))

        assert %{checked: 3, failed: 3} = counts
        refute Enum.any?(warnings, &(&1 =~ "stopped early"))
      end
    end

    test "one org's failing rows do not keep another org's row from being repaired" do
      other = other_org()
      stuck = for _ <- 1..3, do: stale_member().provider_subscription_id
      repairable = stale_member(%{org_id: other})

      answer_with(fn id ->
        if id in stuck,
          do: {:error, :timeout},
          else: {:ok, StubBillingProvider.subscription(id, "canceled")}
      end)

      assert %{checked: 4, failed: 3, changed: 1} =
               ReconcileWorker.run(order: only([org_id(), other]))

      assert reload(repairable).status == :canceled
    end

    test "an outage costs a handful of calls, however the rows are spread" do
      orgs = for _ <- 1..5, do: other_org()
      for org_id <- orgs, _ <- 1..4, do: stale_member(%{org_id: org_id})
      answer_with(fn _id -> {:error, :timeout} end)

      {counts, warnings} = run_log(order: &Enum.filter(&1, fn id -> id in orgs end))
      assert %{checked: 4, failed: 4} = counts
      assert length(asked()) == 4

      # The count is of every org, the ones the test's order left out included.
      left = length(Accounts.list_org_ids()) - 2
      assert [stopped] = Enum.filter(warnings, &(&1 =~ "stopped early"))
      assert stopped =~ "with #{left} more organization(s) not reached"

      # One row in each org never fills one org's three.
      single = for _ <- 1..5, do: other_org()
      for org_id <- single, do: stale_member(%{org_id: org_id})
      assert %{checked: 3, failed: 3} = ReconcileWorker.run(order: only(single))
    end

    # The same orgs would be left out each time a run is cut short. Seeded, so
    # the twenty orders are the same ones every time this test runs.
    test "the orgs are taken in a new order on every run" do
      by_subscription =
        Map.new(1..4, fn _ ->
          m = stale_member(%{org_id: other_org()})
          {m.provider_subscription_id, m.org_id}
        end)

      answer_with(fn _id -> {:error, {:http_status, 404, %{}}} end)

      orders =
        for n <- 1..20 do
          :rand.seed(:exsss, {n, n, n})
          assert %{checked: 4} = ReconcileWorker.run(now: in_hours(24 * n))
          Enum.map(asked(), &by_subscription[&1])
        end

      assert length(Enum.uniq(orders)) > 1
    end

    test "an answer in between, or an error about the row, does not" do
      ids =
        for n <- 1..6, do: stale_member(%{period_ended_hours: 1000 - n}).provider_subscription_id

      StubBillingProvider.put(:subscription, fn id ->
        if rem(Enum.find_index(ids, &(&1 == id)), 3) == 2,
          do: {:error, {:http_status, 404, %{}}},
          else: {:error, :timeout}
      end)

      assert %{checked: 6, failed: 4, ignored: 2} = ReconcileWorker.run()

      StubBillingProvider.put(:subscription, {:error, {:http_status, 400, %{}}})
      assert %{checked: 6, failed: 6} = ReconcileWorker.run(now: in_hours(24))
    end
  end

  describe "warnings" do
    setup do
      configure_billing()
    end

    test "a new answer warns once, then not again for 7 days" do
      m = stale_member()
      answer("active", %{"current_period_end" => DateTime.to_unix(m.current_period_end)})
      assert {%{unchanged: 1}, []} = run_log()

      not_found()

      assert {%{ignored: 1}, [row, summary]} = run_log(now: in_hours(6))
      assert row =~ "does not know subscription"
      assert summary =~ "ignored 1"

      assert {%{ignored: 1}, []} = run_log(now: in_hours(12))
      assert {%{ignored: 1}, []} = run_log(now: in_hours(6 + 24 * 7 - 1))
      assert {%{ignored: 1}, [_row, _summary]} = run_log(now: in_hours(12 + 24 * 7))
    end

    test "a different answer warns at once" do
      stale_member()
      not_found()
      assert {_counts, [_row, _summary]} = run_log()

      answer("some_new_status")
      assert {_counts, [row, _summary]} = run_log(now: in_hours(6))
      assert row =~ ~s("some_new_status")
    end

    test "a repeated failure is quiet per row; the summary still warns" do
      m = stale_member()
      StubBillingProvider.put(:subscription, {:error, {:http_status, 400, %{}}})

      assert {_counts, [row, _summary]} = run_log()
      assert row =~ m.id
      assert {_counts, [summary]} = run_log(now: in_hours(1))
      assert summary =~ "failed 1"
    end
  end

  describe "rows no period end could find" do
    setup do
      configure_billing()
    end

    test "a paying row with no stored period end is checked once nothing happened for a day" do
      answer("canceled")

      by_event = stale_member(%{current_period_end: nil})

      by_age =
        stale_member(%{
          status: :past_due,
          current_period_end: nil,
          last_provider_event_at: nil,
          updated_at: hours_ago(48)
        })

      recent_event =
        stale_member(%{
          current_period_end: nil,
          last_provider_event_at: DateTime.truncate(hours_ago(3), :second),
          updated_at: hours_ago(48)
        })

      recent_row = stale_member(%{current_period_end: nil, last_provider_event_at: nil})

      assert %{checked: 2, changed: 2} = ReconcileWorker.run()
      assert reload(by_event).status == :canceled
      assert reload(by_age).status == :canceled
      assert reload(recent_event).status == :active
      assert reload(recent_row).status == :active
    end

    test "an incomplete row whose subscription was paid is activated and granted" do
      m = stale_member(%{status: :incomplete, current_period_end: nil, activated_at: nil})
      answer("active")

      assert audiences_of(m.user_id) == []
      assert %{checked: 1, changed: 1} = ReconcileWorker.run()

      reloaded = reload(m)
      assert reloaded.status == :active
      assert reloaded.current_period_end
      assert audiences_of(m.user_id) == [@gated]
      assert [%{kind: :activated, metadata: %{"source" => "reconcile"}}] = trail(m)
    end

    test "an incomplete row whose checkout expired is canceled and grants nothing" do
      m = stale_member(%{status: :incomplete, current_period_end: nil, activated_at: nil})
      answer("incomplete_expired")

      assert %{checked: 1, changed: 1} = ReconcileWorker.run()
      assert reload(m).status == :canceled
      assert audiences_of(m.user_id) == []
    end

    test "an incomplete row that is new, or has no subscription, is left alone" do
      StubBillingProvider.put(:subscription, {:raise, "the provider must not be dialed"})
      stale_member(%{status: :incomplete, last_provider_event_at: nil})
      stale_member(%{status: :incomplete, provider_subscription_id: nil})

      assert %{checked: 0} = ReconcileWorker.run()
    end
  end

  # The reconcile stopped logging these itself (#3878); a delivered event's
  # path must not have.
  describe "a delivered event" do
    setup do
      configure_billing()
    end

    defp updated_event(m, subscription) do
      %{
        "id" => "evt_#{uniq()}",
        "type" => "customer.subscription.updated",
        "created" => DateTime.to_unix(DateTime.utc_now()),
        "data" => %{
          "object" =>
            Map.put(subscription, "metadata", %{"membership_id" => m.id, "org_id" => m.org_id})
        }
      }
    end

    test "still warns every time, and answers a plain reason" do
      m = stale_member()
      comped = stale_member(%{status: :comped})
      sub = &StubBillingProvider.subscription/2

      cases = [
        {updated_event(m, sub.(m.provider_subscription_id, "some_new_status")), :unknown_status,
         "unknown provider subscription status"},
        {updated_event(m, sub.("sub_other", "active")), :other_subscription, "holds"},
        {updated_event(comped, sub.(comped.provider_subscription_id, "active")),
         :comped_not_provider_managed, "is comped"}
      ]

      for {event, reason, text} <- cases, _twice <- 1..2 do
        {result, log} = with_log(fn -> Subscriptions.apply(event) end)
        assert result == {:ignored, reason}
        assert log =~ "[warning]"
        assert log =~ text
      end
    end

    test "without a period end keeps the stored one" do
      m = stale_member()
      sub = StubBillingProvider.subscription(m.provider_subscription_id, "past_due")

      assert {:ok, _} =
               Subscriptions.apply(updated_event(m, Map.delete(sub, "current_period_end")))

      reloaded = reload(m)
      assert reloaded.status == :past_due
      assert DateTime.compare(reloaded.current_period_end, m.current_period_end) == :eq
    end

    test "completing a checkout without a period end keeps the stored one, for that subscription only" do
      for {completed, kept?} <- [{:same, true}, {"sub_new_#{uniq()}", false}] do
        m = stale_member(%{status: :incomplete})
        id = if completed == :same, do: m.provider_subscription_id, else: completed

        StubBillingProvider.put(
          :subscription,
          id |> StubBillingProvider.subscription("active") |> Map.delete("current_period_end")
        )

        event = %{
          "id" => "evt_#{uniq()}",
          "type" => "checkout.session.completed",
          "created" => DateTime.to_unix(DateTime.utc_now()),
          "data" => %{
            "object" => %{
              "mode" => "subscription",
              "customer" => "cus_stub",
              "subscription" => id,
              "metadata" => %{"membership_id" => m.id, "org_id" => m.org_id}
            }
          }
        }

        assert {:ok, _} = Subscriptions.apply(event)
        reloaded = reload(m)
        assert reloaded.status == :active
        assert reloaded.provider_subscription_id == id
        assert is_nil(reloaded.current_period_end) != kept?
      end
    end

    test "for an erased account still settles as applied, changing nothing" do
      m = erased_member()
      sub = StubBillingProvider.subscription(m.provider_subscription_id, "canceled")

      assert {:ok, _} = Subscriptions.apply(updated_event(m, sub))
      assert reload(m).status == :active
      assert trail(m) == []
    end
  end
end
