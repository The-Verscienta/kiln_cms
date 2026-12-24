defmodule KilnCMS.Billing.WebhookEventUnknownValuesTest do
  @moduledoc """
  A provider webhook event whose `status` or `provider` a newer release wrote
  (#3508, part C). It loads, and nothing is applied, redriven, given up on or
  purged because of the value.

  The table's check constraints refuse such a value until the newer release's
  migration widens them, so each test drops them, as that migration would have.
  `ALTER TABLE` locks the table until the sandbox rolls back: tagged
  `:table_lock`, excluded from the normal run and run alone
  (`mix test --only table_lock`).
  """
  use KilnCMSWeb.ConnCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.Billing
  alias KilnCMS.Billing.Providers.Stripe.Signature
  alias KilnCMS.Billing.WebhookEvent
  alias KilnCMS.Billing.WebhookWorker
  alias KilnCMS.CMS.Audiences
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Repo
  alias KilnCMS.Types.UnknownAtom

  @moduletag :table_lock
  @moduletag :capture_log
  @table "billing_webhook_events"
  @secret "whsec_test_secret"

  setup do
    for column <- ~w(status provider) do
      Repo.query!("ALTER TABLE #{@table} DROP CONSTRAINT #{@table}_#{column}_must_be_known")
    end

    previous = Application.get_env(:kiln_cms, KilnCMS.Billing, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Billing,
      Keyword.put(previous, :provider, KilnCMS.StubBillingProvider)
    )

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Billing, previous)
      Application.delete_env(:kiln_cms, :stub_billing_provider)
    end)

    # Configured, so nothing but the unknown value stands in the way.
    settings = Billing.ensure_settings!()

    for {key, value} <- [secret_key: "sk_test_abc", webhook_secret: @secret],
        do: {:ok, _} = Billing.store_billing_secret(settings, key, value, authorize?: false)

    :ok
  end

  defp unknown, do: NewerReleaseRows.unknown()
  defp uniq, do: System.unique_integer([:positive])
  defp ago(days), do: DateTime.add(DateTime.utc_now(), -days, :day)
  defp stored(row), do: NewerReleaseRows.stored_row(@table, row.id)

  # Old enough for the sweeper to act on it, were the value known.
  defp event!(column, attrs) do
    at = Map.get(attrs, :at, DateTime.add(DateTime.utc_now(), -3600))

    row =
      Ash.Seed.seed!(
        WebhookEvent,
        Map.merge(
          %{
            provider_event_id: "evt_#{uniq()}",
            type: "ping",
            payload: %{"type" => "ping"},
            redrive_count: 0,
            inserted_at: at,
            updated_at: at
          },
          Map.delete(attrs, :at)
        )
      )

    if column, do: NewerReleaseRows.triggered_column!(@table, row.id, column)
    row
  end

  defp load!(row), do: Billing.get_webhook_event!(row.id, actor: Billing.system())

  defp sweep do
    AshOban.schedule_and_run_triggers(WebhookEvent,
      drain_queues?: true,
      with_recursion: true,
      with_scheduled: true
    )
  end

  # A paid checkout that would grant an audience if it were applied.
  defp checkout! do
    KilnCMS.StubBillingProvider.put(
      :subscription,
      KilnCMS.StubBillingProvider.subscription("sub_stub", "active")
    )

    user =
      Ash.Seed.seed!(User, %{
        email: "unknown-event-#{uniq()}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    org_id = Accounts.default_org_id()

    tier =
      Billing.create_tier!(
        %{
          name: "Supporter",
          slug: "supporter-#{uniq()}",
          audience: hd(Audiences.gated()),
          provider_price_id: "price_#{uniq()}"
        },
        authorize?: false,
        tenant: org_id
      )

    membership =
      Ash.Seed.seed!(Billing.Membership, %{
        org_id: org_id,
        user_id: user.id,
        tier_id: tier.id,
        status: :incomplete
      })

    payload = %{
      "id" => "evt_#{uniq()}",
      "type" => "checkout.session.completed",
      "data" => %{
        "object" => %{
          "object" => "checkout.session",
          "id" => "cs_#{uniq()}",
          "mode" => "subscription",
          "customer" => "cus_123",
          "subscription" => "sub_#{uniq()}",
          "metadata" => %{
            "membership_id" => membership.id,
            "org_id" => org_id,
            "user_id" => user.id
          }
        }
      }
    }

    {payload, user, membership}
  end

  defp audiences(user), do: Accounts.get_user!(user.id, authorize?: false).audiences

  for column <- ~w(status provider) do
    describe "an unknown #{column}" do
      @describetag column: column

      test "loads, and the job applies nothing, grants nothing and retries", %{column: column} do
        {payload, user, membership} = checkout!()

        row =
          event!(column, %{
            provider_event_id: payload["id"],
            type: payload["type"],
            payload: payload
          })

        assert Map.fetch!(load!(row), String.to_existing_atom(column)) ==
                 %UnknownAtom{value: unknown()}

        before = stored(row)

        log =
          capture_log(fn ->
            assert {:error, message} =
                     perform_job(WebhookWorker, %{webhook_event_id: row.id})

            assert message =~ unknown()
          end)

        assert log =~ "not applied"
        assert stored(row) == before
        assert audiences(user) == []

        assert Ash.reload!(membership, authorize?: false, tenant: membership.org_id).status ==
                 :incomplete

        # The same event with a value this release knows does grant.
        control = event!(nil, %{type: payload["type"], payload: payload})
        assert :ok = perform_job(WebhookWorker, %{webhook_event_id: control.id})
        assert audiences(user) == [hd(Audiences.gated())]
      end

      test "no direct claim, redrive or give-up writes it", %{column: column} do
        row = event!(column, %{})
        before = stored(row)
        loaded = load!(row)
        opts = [authorize?: false]

        for write <- [
              &Billing.claim_webhook_event/3,
              &Billing.redrive_webhook_event/3,
              &Billing.give_up_webhook_event/3
            ] do
          assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
                   write.(loaded, %{}, opts)
        end

        assert stored(row) == before
      end

      test "the sweeper neither redrives it nor gives up on it, at any age", %{column: column} do
        rows = for at <- [ago(1), ago(400)], do: event!(column, %{at: at})
        never_swept = event!(column, %{redrive_count: nil})
        before = Enum.map([never_swept | rows], &stored/1)

        assert %{failure: 0, discard: 0} = sweep()

        assert Enum.map([never_swept | rows], &stored/1) == before
        assert all_enqueued(worker: WebhookWorker) == []
      end
    end
  end

  test "the purge keeps an unknown status at any age, and deletes a settled row of an unknown provider" do
    held = event!("status", %{status: :processed, at: ago(4000)})
    settled = event!("provider", %{status: :processed, at: ago(4000)})
    failed = event!("provider", %{status: :failed, at: ago(4000)})

    assert {:ok, 1} = Billing.purge_webhook_events()

    assert stored(held)["status"] == unknown()
    assert stored(failed)["provider"] == unknown()

    assert {:ok, nil} =
             Billing.get_webhook_event(settled.id, authorize?: false, not_found_error?: false)

    assert {:error, _} = Billing.purge_webhook_event(load!(held), actor: Billing.system())
    assert stored(held)
  end

  # What `require_atomic? true` rests on: the `UPDATE` computes the new status
  # from the row's own, and casts it back to the column.
  test "redrive and give-up still release a stale claim in their own UPDATE" do
    for {action, attrs} <- [redrive: %{}, give_up: %{redrive_count: 3}] do
      row = event!(nil, Map.put(attrs, :status, :processing))
      # Stale on purpose: the struct says `:received`, the row `:processing`.
      stale = %{load!(row) | status: :received}

      updated =
        stale
        |> Ash.Changeset.for_update(action, %{}, authorize?: false)
        |> Ash.update!()

      assert updated.status == :failed
      assert stored(row)["status"] == "failed"
    end

    known = event!(nil, %{status: :received})
    Billing.redrive_webhook_event!(load!(known), %{}, authorize?: false)
    assert stored(known)["status"] == "received"
  end

  describe "a redelivery" do
    defp deliver(payload) do
      body = Jason.encode!(payload)
      at = System.system_time(:second)

      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header(
        "stripe-signature",
        "t=#{at},v1=#{Signature.sign(at, body, @secret)}"
      )
      |> post("/billing/webhooks/stripe", body)
    end

    test "of an event in an unknown status is not acknowledged and queues nothing" do
      {payload, user, _membership} = checkout!()
      row = event!("status", %{provider_event_id: payload["id"], type: payload["type"]})

      assert deliver(payload).status == 500
      assert all_enqueued(worker: WebhookWorker) == []
      assert stored(row)["status"] == unknown()
      assert audiences(user) == []
    end

    test "is not confused by another provider's event with the same id" do
      {payload, _user, _membership} = checkout!()
      other = event!("provider", %{provider_event_id: payload["id"]})

      assert deliver(payload).status == 200
      assert deliver(payload).status == 200
      assert [_job] = all_enqueued(worker: WebhookWorker)
      assert stored(other)["provider"] == unknown()
    end
  end
end
