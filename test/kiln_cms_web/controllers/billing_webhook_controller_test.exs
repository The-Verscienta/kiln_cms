defmodule KilnCMSWeb.BillingWebhookControllerTest do
  @moduledoc """
  The inbound webhook receiver, end to end.

  `async: false`: these tests configure billing credentials on the instance-wide
  settings singleton and drive `Req.Test` stubs, neither of which is per-test
  isolated.

  The replay tests are the ones that matter — they are the acceptance criterion
  "webhook replay / duplicate delivery cannot double-grant, double-revoke, or
  corrupt membership state" expressed executably, and they exercise all three
  idempotency layers independently.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.Billing
  alias KilnCMS.Billing.Providers.Stripe.Signature
  alias KilnCMS.Billing.ReconcileWorker
  alias KilnCMS.Billing.UnreadableKeys
  alias KilnCMS.CMS.Audiences

  @gated hd(Audiences.gated())
  @secret "whsec_test_secret"
  @path "/billing/webhooks/stripe"

  setup do
    # The provider double is selected through APP ENV, not `Req.Test`. A
    # `Req.Test` stub is process-scoped and the Oban worker runs in a different
    # process, so it falls through to the real network — which made an earlier
    # version of this file issue a live request to the payment provider.
    # Merged into (and restored over) the existing key rather than replacing
    # it: the key also carries config/test.exs's `req_options` Req.Test plug.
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

    settings = Billing.ensure_settings!()

    {:ok, settings} =
      Billing.store_billing_secret(settings, :secret_key, "sk_test_abc", authorize?: false)

    {:ok, _settings} =
      Billing.store_billing_secret(settings, :webhook_secret, @secret, authorize?: false)

    :ok
  end

  defp default_org_id, do: Accounts.default_org_id()

  defp member do
    Ash.Seed.seed!(User, %{
      email: "member-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :viewer
    })
  end

  defp tier(org_id \\ nil) do
    Billing.create_tier!(
      %{
        name: "Supporter",
        slug: "supporter-#{System.unique_integer([:positive])}",
        audience: @gated,
        provider_price_id: "price_#{System.unique_integer([:positive])}"
      },
      authorize?: false,
      tenant: org_id || default_org_id()
    )
  end

  defp membership(user, tier, status \\ :incomplete, org_id \\ nil) do
    Ash.Seed.seed!(Billing.Membership, %{
      org_id: org_id || default_org_id(),
      user_id: user.id,
      tier_id: tier.id,
      status: status
    })
  end

  defp audiences_of(user_id) do
    {:ok, user} = Accounts.get_user(user_id, authorize?: false)
    user.audiences
  end

  # A `checkout.session.completed` whose metadata makes it self-describing.
  defp checkout_event(membership, opts \\ []) do
    %{
      "id" => Keyword.get(opts, :id, "evt_#{System.unique_integer([:positive])}"),
      "type" => "checkout.session.completed",
      "data" => %{
        "object" => %{
          "object" => "checkout.session",
          "id" => "cs_#{System.unique_integer([:positive])}",
          "mode" => "subscription",
          "customer" => "cus_123",
          "subscription" => "sub_#{System.unique_integer([:positive])}",
          "metadata" => %{
            "membership_id" => membership.id,
            "org_id" => membership.org_id,
            "user_id" => membership.user_id
          }
        }
      }
    }
  end

  defp subscription_event(type, membership, attrs) do
    %{
      "id" => "evt_#{System.unique_integer([:positive])}",
      "type" => type,
      "data" => %{
        "object" =>
          Map.merge(
            %{
              "object" => "subscription",
              "id" => "sub_#{System.unique_integer([:positive])}",
              "customer" => "cus_123",
              "metadata" => %{
                "membership_id" => membership.id,
                "org_id" => membership.org_id,
                "user_id" => membership.user_id
              }
            },
            attrs
          )
      }
    }
  end

  # `checkout.session.completed` retrieves the subscription so the happy path
  # activates on one event; point the double at the status this test wants.
  defp stub_subscription(status \\ "active") do
    KilnCMS.StubBillingProvider.put(
      :subscription,
      KilnCMS.StubBillingProvider.subscription("sub_stub", status)
    )
  end

  defp post_event(conn, event, opts \\ []) do
    body = Jason.encode!(event)
    timestamp = Keyword.get(opts, :timestamp, System.system_time(:second))
    signature = Keyword.get(opts, :signature, Signature.sign(timestamp, body, @secret))

    conn = if host = opts[:host], do: %{conn | host: host}, else: conn

    conn
    |> put_req_header("content-type", "application/json")
    |> then(fn c ->
      case Keyword.get(opts, :header, :sign) do
        :sign -> put_req_header(c, "stripe-signature", "t=#{timestamp},v1=#{signature}")
        :none -> c
        raw -> put_req_header(c, "stripe-signature", raw)
      end
    end)
    |> post(@path, body)
  end

  defp event_rows do
    Billing.WebhookEvent
    |> Ash.Query.for_read(:read, %{}, authorize?: false)
    |> Ash.read!()
  end

  defp row_for(event_id), do: Enum.find(event_rows(), &(&1.provider_event_id == event_id))

  # Makes a claim look `minutes` old without sleeping: the reclaim test is on
  # `updated_at`, which the claim bumped.
  defp age(row, minutes) do
    at = DateTime.add(DateTime.utc_now(), -minutes * 60, :second)

    import Ecto.Query

    {1, _} =
      KilnCMS.Repo.update_all(from(e in Billing.WebhookEvent, where: e.id == ^row.id),
        set: [updated_at: at]
      )

    :ok
  end

  defp set_status(row, status) do
    import Ecto.Query

    {1, _} =
      KilnCMS.Repo.update_all(from(e in Billing.WebhookEvent, where: e.id == ^row.id),
        set: [status: status]
      )

    :ok
  end

  defp perform(row),
    do: KilnCMS.Billing.WebhookWorker.perform(%Oban.Job{args: %{"webhook_event_id" => row.id}})

  defp event_jobs do
    import Ecto.Query

    KilnCMS.Repo.all(
      from(j in Oban.Job, where: j.worker == "KilnCMS.Billing.WebhookWorker", select: j)
    )
  end

  defp membership_events(membership_id) do
    Billing.membership_events!(membership_id, authorize?: false, tenant: default_org_id())
  end

  describe "replay and duplicate delivery" do
    test "the identical event twice grants exactly once", %{conn: conn} do
      # The acceptance criterion, layer by layer.
      stub_subscription()
      u = member()
      m = membership(u, tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      assert audiences_of(u.id) == [@gated]
      assert length(membership_events(m.id)) == 1
      assert length(event_rows()) == 1

      # Layer 1: the unique identity on the dedupe insert.
      assert post_event(build_conn(), event).status == 200
      KilnCMS.DataCase.drain_oban()

      assert audiences_of(u.id) == [@gated]
      assert length(membership_events(m.id)) == 1, "a replay must not append a second audit row"
      assert length(event_rows()) == 1, "a replay must not insert a second event row"
    end

    test "re-running the worker on the same event row is cancelled", %{conn: conn} do
      # Layer 2: the atomic claim. Oban can execute a job more than once.
      stub_subscription()
      u = member()
      m = membership(u, tier())

      assert post_event(conn, checkout_event(m)).status == 200
      KilnCMS.DataCase.drain_oban()

      [row] = event_rows()

      assert {:cancel, :already_claimed} =
               KilnCMS.Billing.WebhookWorker.perform(%Oban.Job{
                 args: %{"webhook_event_id" => row.id}
               })

      assert length(membership_events(m.id)) == 1
      assert audiences_of(u.id) == [@gated]
    end

    test "two concurrent deliveries of one event insert a single row", %{conn: conn} do
      stub_subscription()
      u = member()
      m = membership(u, tier())
      event = checkout_event(m)

      # Both are acked; only one row exists.
      assert post_event(conn, event).status == 200
      assert post_event(build_conn(), event).status == 200

      assert length(event_rows()) == 1

      KilnCMS.DataCase.drain_oban()
      assert audiences_of(u.id) == [@gated]
      assert length(membership_events(m.id)) == 1
    end
  end

  describe "signature verification" do
    test "a body mutated after signing is rejected", %{conn: conn} do
      # The raw-body assertion at the HTTP boundary.
      u = member()
      m = membership(u, tier())
      event = checkout_event(m)

      body = Jason.encode!(event)
      timestamp = System.system_time(:second)
      signature = Signature.sign(timestamp, body, @secret)
      tampered = String.replace(body, "subscription", "subscriptio_")

      resp =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("stripe-signature", "t=#{timestamp},v1=#{signature}")
        |> post(@path, tampered)

      assert resp.status == 400
      assert event_rows() == []
      assert audiences_of(u.id) == []
    end

    test "a missing signature header is rejected", %{conn: conn} do
      m = membership(member(), tier())

      assert post_event(conn, checkout_event(m), header: :none).status == 400
      assert event_rows() == []
    end

    test "a stale timestamp is rejected", %{conn: conn} do
      m = membership(member(), tier())
      stale = System.system_time(:second) - 4000

      assert post_event(conn, checkout_event(m), timestamp: stale).status == 400
      assert event_rows() == []
    end

    test "a garbage signature header is rejected, not a crash", %{conn: conn} do
      m = membership(member(), tier())

      assert post_event(conn, checkout_event(m), header: "nonsense").status == 400
      assert event_rows() == []
    end

    test "an empty body is rejected before verification, not treated as signed" do
      # The signature is over the raw bytes, so an empty body can be signed
      # perfectly well — `raw_body/1` is what refuses it. 400 rather than 500:
      # a 5xx here makes the provider retry for days and then disable the
      # endpoint, and there is nothing to retry.
      timestamp = System.system_time(:second)

      conn =
        KilnCMS.RateLimitHelpers.client_conn(Phoenix.ConnTest.build_conn())
        |> elem(0)
        |> put_req_header("content-type", "application/json")
        |> put_req_header(
          "stripe-signature",
          "t=#{timestamp},v1=#{Signature.sign(timestamp, "", @secret)}"
        )
        |> post(@path, "")

      assert conn.status == 400
      assert event_rows() == []
    end

    test "a correctly signed body that is not an event is rejected", %{conn: conn} do
      # Verification passes — the bytes really are signed with our secret — and
      # the payload still names no event. `identify/1` is the guard, and its
      # answer has to be a 400 rather than a match error further in.
      assert post_event(conn, %{"not" => "an event"}).status == 400

      assert post_event(conn, %{"id" => 123, "type" => "checkout.session.completed"}).status ==
               400

      assert event_rows() == []
    end

    test "a body with unusual key order and non-ASCII metadata still verifies", %{conn: conn} do
      # The regression guard: this fails the moment anyone re-encodes the parsed
      # body instead of using the preserved raw bytes.
      stub_subscription()
      u = member()
      m = membership(u, tier())

      body =
        ~s({"type":"checkout.session.completed","id":"evt_unicode","data":{"object":{"note":"café — ünïcode","mode":"subscription","object":"checkout.session","subscription":"sub_x","customer":"cus_123","metadata":{"user_id":"#{m.user_id}","org_id":"#{m.org_id}","membership_id":"#{m.id}"}}}})

      timestamp = System.system_time(:second)

      resp =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header(
          "stripe-signature",
          "t=#{timestamp},v1=#{Signature.sign(timestamp, body, @secret)}"
        )
        |> post(@path, body)

      assert resp.status == 200
      KilnCMS.DataCase.drain_oban()
      assert audiences_of(u.id) == [@gated]
    end
  end

  describe "host independence" do
    test "the event lands in the org named by its metadata, not the request host", %{conn: conn} do
      # `SetTenant` resolves from `conn.host` and falls back to the DEFAULT org for
      # an unknown host, so a receiver that trusted the ambient tenant would write
      # into the wrong site. This is that hazard as an assertion.
      stub_subscription()
      u = member()
      m = membership(u, tier())

      assert post_event(conn, checkout_event(m), host: "totally-unknown-host.invalid").status ==
               200

      KilnCMS.DataCase.drain_oban()

      {:ok, reloaded} = Billing.get_membership(m.id, authorize?: false, tenant: m.org_id)
      assert reloaded.status == :active
      assert audiences_of(u.id) == [@gated]
    end
  end

  describe "state machine" do
    test "subscription.deleted revokes", %{conn: conn} do
      u = member()
      m = membership(u, tier(), :active)

      # Grant first.
      {:ok, _delta} = KilnCMS.Billing.Entitlements.recompute(u.id)
      assert audiences_of(u.id) == [@gated]

      event = subscription_event("customer.subscription.deleted", m, %{"status" => "canceled"})
      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      assert audiences_of(u.id) == []
    end

    test "invoice.payment_failed sets past_due and KEEPS the audience", %{conn: conn} do
      u = member()
      m = membership(u, tier(), :active)
      {:ok, _delta} = KilnCMS.Billing.Entitlements.recompute(u.id)

      event = %{
        "id" => "evt_failed_#{System.unique_integer([:positive])}",
        "type" => "invoice.payment_failed",
        "data" => %{
          "object" => %{
            "object" => "invoice",
            "customer" => "cus_123",
            "metadata" => %{
              "membership_id" => m.id,
              "org_id" => m.org_id,
              "user_id" => m.user_id
            }
          }
        }
      }

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      {:ok, reloaded} = Billing.get_membership(m.id, authorize?: false, tenant: m.org_id)
      assert reloaded.status == :past_due
      # Dunning is still in progress — access must survive it.
      assert audiences_of(u.id) == [@gated]
    end

    test "invoice.payment_failed on a canceled membership is ignored", %{conn: conn} do
      u = member()
      m = membership(u, tier(), :canceled)

      event = %{
        "id" => "evt_late_#{System.unique_integer([:positive])}",
        "type" => "invoice.payment_failed",
        "data" => %{
          "object" => %{
            "object" => "invoice",
            "metadata" => %{"membership_id" => m.id, "org_id" => m.org_id}
          }
        }
      }

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      {:ok, reloaded} = Billing.get_membership(m.id, authorize?: false, tenant: m.org_id)
      assert reloaded.status == :canceled

      [row] = event_rows()
      assert row.status == :ignored
    end

    test "an unpaid subscription revokes — dunning is exhausted", %{conn: conn} do
      u = member()
      m = membership(u, tier(), :active)
      {:ok, _delta} = KilnCMS.Billing.Entitlements.recompute(u.id)

      event = subscription_event("customer.subscription.updated", m, %{"status" => "unpaid"})
      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      assert audiences_of(u.id) == []
    end

    # #2774: erasure cancels the membership locally and drops its provider
    # ids; the provider still renews the subscription every period, and the
    # event still resolves the row by its metadata.
    test "a renewal for an erased account revives nothing", %{conn: conn} do
      u = member()
      m = membership(u, tier(), :active)
      {:ok, _delta} = KilnCMS.Billing.Entitlements.recompute(u.id)

      Accounts.anonymize_user!(u, authorize?: false)
      KilnCMS.DataCase.drain_oban()
      events = length(membership_events(m.id))

      event =
        subscription_event("customer.subscription.updated", m, %{
          "status" => "active",
          "id" => "sub_renewed",
          "customer" => "cus_renewed"
        })

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      reloaded = Billing.get_membership!(m.id, authorize?: false, tenant: default_org_id())
      assert reloaded.status == :canceled
      assert reloaded.provider_subscription_id == nil
      assert reloaded.provider_customer_id == nil

      # No audit row, no outbound `membership.activated`, no audience.
      assert length(membership_events(m.id)) == events

      refute Enum.any?(
               KilnCMS.Repo.all(Oban.Job),
               &(&1.worker == "KilnCMS.Billing.MembershipWebhookWorker" and
                   &1.args["membership_id"] == m.id and &1.args["to_status"] == "active")
             )

      assert audiences_of(u.id) == []

      # Settled, not left to retry.
      assert [%{status: :processed, error: nil}] =
               Enum.filter(event_rows(), &(&1.provider_event_id == event["id"]))
    end

    test "cancel_at_period_end keeps access while the provider says active", %{conn: conn} do
      u = member()
      m = membership(u, tier(), :active)
      {:ok, _delta} = KilnCMS.Billing.Entitlements.recompute(u.id)

      event =
        subscription_event("customer.subscription.updated", m, %{
          "status" => "active",
          "cancel_at_period_end" => true,
          "current_period_end" =>
            DateTime.utc_now() |> DateTime.add(10, :day) |> DateTime.to_unix()
        })

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      {:ok, reloaded} = Billing.get_membership(m.id, authorize?: false, tenant: m.org_id)
      assert reloaded.cancel_at_period_end
      assert reloaded.current_period_end
      # No local timer: the provider is still saying active, so access remains.
      assert audiences_of(u.id) == [@gated]
    end

    test "the audit trail records the audience delta and the causing event", %{conn: conn} do
      stub_subscription()
      u = member()
      m = membership(u, tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      [audit] = membership_events(m.id)
      assert audit.audiences_added == [@gated]
      assert audit.audiences_removed == []
      assert audit.to_status == :active
      assert audit.provider_event_id == event["id"]
      # Webhook-driven, so no human actor — the provenance is the event id.
      refute audit.actor_id
    end
  end

  # #2749: a provider event is not applied over newer state or another
  # subscription's state.
  describe "event ordering and subscription identity" do
    defp event_status(event),
      do: Enum.find(event_rows(), &(&1.provider_event_id == event["id"]))

    test "a deleted event for an abandoned subscription is settled :ignored", %{conn: conn} do
      u = member()

      m =
        Ash.Seed.seed!(Billing.Membership, %{
          org_id: default_org_id(),
          user_id: u.id,
          tier_id: tier().id,
          status: :active,
          provider_subscription_id: "sub_paid"
        })

      {:ok, _delta} = KilnCMS.Billing.Entitlements.recompute(u.id)

      event =
        subscription_event("customer.subscription.deleted", m, %{
          "id" => "sub_abandoned",
          "status" => "canceled"
        })

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      assert %{status: :ignored, error: "other_subscription"} = event_status(event)
      reloaded = Billing.get_membership!(m.id, authorize?: false, tenant: m.org_id)
      assert reloaded.status == :active
      assert reloaded.provider_subscription_id == "sub_paid"
      assert audiences_of(u.id) == [@gated]
    end

    test "a retried event older than the applied one is settled :ignored", %{conn: conn} do
      u = member()

      m =
        Ash.Seed.seed!(Billing.Membership, %{
          org_id: default_org_id(),
          user_id: u.id,
          tier_id: tier().id,
          status: :active,
          provider_subscription_id: "sub_paid"
        })

      now = System.os_time(:second)

      deleted =
        "customer.subscription.deleted"
        |> subscription_event(m, %{"id" => "sub_paid", "status" => "canceled"})
        |> Map.put("created", now)

      late =
        "customer.subscription.updated"
        |> subscription_event(m, %{"id" => "sub_paid", "status" => "active"})
        |> Map.put("created", now - 60)

      assert post_event(conn, deleted).status == 200
      KilnCMS.DataCase.drain_oban()
      assert post_event(conn, late).status == 200
      KilnCMS.DataCase.drain_oban()

      assert %{status: :processed} = event_status(deleted)
      assert %{status: :ignored, error: "out_of_order"} = event_status(late)

      assert Billing.get_membership!(m.id, authorize?: false, tenant: m.org_id).status ==
               :canceled
    end

    test "checkout completion for another subscription on a paying row is ignored" do
      stub_subscription()
      u = member()

      m =
        Ash.Seed.seed!(Billing.Membership, %{
          org_id: default_org_id(),
          user_id: u.id,
          tier_id: tier().id,
          status: :active,
          provider_subscription_id: "sub_paid"
        })

      event = put_in(checkout_event(m), ["data", "object", "subscription"], "sub_stub")

      assert {:ignored, :other_subscription} = Billing.Subscriptions.apply(event)

      reloaded = Billing.get_membership!(m.id, authorize?: false, tenant: m.org_id)
      assert reloaded.provider_subscription_id == "sub_paid"
    end

    test "an event in the same second as the checkout, or later with a fast local clock, still applies" do
      stub_subscription()

      # `created` values a few seconds in the past: the local clock is ahead of
      # the provider's, as it can be. The old stamp (`utc_now`) put the row's
      # mark ahead of these and dropped the cancellation.
      for {session_at, later_at} <- [{10, 10}, {10, 5}] do
        m =
          Ash.Seed.seed!(Billing.Membership, %{
            org_id: default_org_id(),
            user_id: member().id,
            tier_id: tier().id,
            status: :incomplete
          })

        now = System.os_time(:second)

        checkout =
          m
          |> checkout_event()
          |> put_in(["data", "object", "subscription"], "sub_stub")
          |> Map.put("created", now - session_at)

        assert {:ok, _} = Billing.Subscriptions.apply(checkout)

        canceled =
          "customer.subscription.deleted"
          |> subscription_event(m, %{"id" => "sub_stub", "status" => "canceled"})
          |> Map.put("created", now - later_at)

        assert {:ok, _} = Billing.Subscriptions.apply(canceled)

        assert Billing.get_membership!(m.id, authorize?: false, tenant: m.org_id).status ==
                 :canceled
      end
    end

    test "checkout completion is a live state: exempt from the stale check, stamped with its own created" do
      stub_subscription()
      u = member()

      m =
        Ash.Seed.seed!(Billing.Membership, %{
          org_id: default_org_id(),
          user_id: u.id,
          tier_id: tier().id,
          status: :incomplete,
          provider_subscription_id: "sub_stub"
        })

      event =
        m
        |> checkout_event()
        |> put_in(["data", "object", "subscription"], "sub_stub")
        |> Map.put("created", System.os_time(:second) - 3600)

      assert {:ok, _} = Billing.Subscriptions.apply(event)

      reloaded = Billing.get_membership!(m.id, authorize?: false, tenant: m.org_id)
      assert reloaded.status == :active
      assert DateTime.to_unix(reloaded.last_provider_event_at) == event["created"]
    end

    test "a checkout older than the stamp still applies, but leaves the stamp where it was" do
      # A replayed checkout (#3159): applied, as a live state is, but stamping
      # its older `created` would let an event the stamp already outranks
      # apply after it.
      stub_subscription()
      u = member()
      stored = DateTime.add(DateTime.utc_now(), 1, :day) |> DateTime.truncate(:second)

      m =
        Ash.Seed.seed!(Billing.Membership, %{
          org_id: default_org_id(),
          user_id: u.id,
          tier_id: tier().id,
          status: :incomplete,
          provider_subscription_id: "sub_stub",
          last_provider_event_at: stored
        })

      event =
        m
        |> checkout_event()
        |> put_in(["data", "object", "subscription"], "sub_stub")
        |> Map.put("created", System.os_time(:second) - 3600)

      assert {:ok, _} = Billing.Subscriptions.apply(event)

      reloaded = Billing.get_membership!(m.id, authorize?: false, tenant: m.org_id)
      assert reloaded.status == :active
      assert DateTime.compare(reloaded.last_provider_event_at, stored) == :eq
    end
  end

  describe "governance visibility" do
    test "the entitlement change appears in the governance trail", %{conn: conn} do
      # The acceptance criterion "every entitlement change is visible in the
      # governance audit trail". The rows exist regardless; this asserts something
      # actually surfaces them.
      stub_subscription()
      u = member()
      t = tier()
      m = membership(u, t)

      event = checkout_event(m)
      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      assert [entry] = KilnCMS.Governance.entitlement_index(default_org_id())

      assert entry.kind == :activated
      assert entry.to_status == :active
      assert entry.added == [@gated]
      assert entry.removed == []
      assert entry.provider_event_id == event["id"]
      assert entry.member == to_string(u.email)
      assert entry.tier == t.name
      # No human caused it, so no actor — the provenance is the provider event.
      refute entry.actor
    end

    test "the trail is scoped to the requesting site", %{conn: conn} do
      stub_subscription()
      u = member()
      m = membership(u, tier())

      assert post_event(conn, checkout_event(m)).status == 200
      KilnCMS.DataCase.drain_oban()

      other =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "Other",
          slug: "other-#{System.unique_integer([:positive])}"
        })

      assert KilnCMS.Governance.entitlement_index(other.id) == []
    end
  end

  describe "events that write nothing" do
    test "an unhandled event type is acked without a row", %{conn: conn} do
      event = %{
        "id" => "evt_unhandled",
        "type" => "customer.updated",
        "data" => %{"object" => %{}}
      }

      assert post_event(conn, event).status == 200
      assert event_rows() == []
    end

    test "an unresolvable event is recorded and ignored", %{conn: conn} do
      event = %{
        "id" => "evt_orphan",
        "type" => "customer.subscription.deleted",
        "data" => %{
          "object" => %{
            "object" => "subscription",
            "id" => "sub_nobody",
            "customer" => "cus_nobody"
          }
        }
      }

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      [row] = event_rows()
      assert row.status == :ignored
    end

    test "a non-subscription checkout is ignored", %{conn: conn} do
      m = membership(member(), tier())

      event =
        m
        |> checkout_event()
        |> put_in(["data", "object", "mode"], "payment")

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      [row] = event_rows()
      assert row.status == :ignored
    end

    test "metadata naming another user's membership is refused", %{conn: conn} do
      # A signature-verified event whose metadata disagrees with our own row is a
      # bug or an attack; it must not write.
      stub_subscription()
      victim = member()
      m = membership(victim, tier())

      event =
        m
        |> checkout_event()
        |> put_in(["data", "object", "metadata", "user_id"], Ash.UUID.generate())

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()

      assert audiences_of(victim.id) == []
      [row] = event_rows()
      assert row.status == :ignored
    end
  end

  describe "unconfigured instance" do
    test "the route 404s when billing has no credentials", %{conn: conn} do
      {:ok, settings} =
        Billing.clear_billing_credentials(Billing.ensure_settings!(), authorize?: false)

      refute settings.secret_key_encrypted

      m = membership(member(), tier())

      # 404 rather than 503: an unconfigured instance shouldn't confirm the route
      # exists at all.
      assert refused_log(conn, checkout_event(m)) == []
      assert event_rows() == []
    end
  end

  # Set up but unreadable is logged; the answer is the same 404 (#4035).
  describe "secrets that can't be read" do
    setup do
      rearm = fn -> Enum.each([:webhook, :reconcile], &UnreadableKeys.rearm/1) end
      rearm.()
      on_exit(rearm)
      %{event: checkout_event(membership(member(), tier()))}
    end

    test "answer an empty 404 and one warning, without the keys", %{conn: conn, event: event} do
      orphan(:secret_key, "sk_test_abc")

      assert [line] = refused_log(conn, event)
      assert line =~ "[warning]"
      assert line =~ "refused with 404, provider events are not received until this is fixed"
      assert line =~ "the API key can't be read"
      assert line =~ "SECRET_KEY_BASE"
      refute line =~ "webhook signing secret"
      assert event_rows() == []

      assert refused_log(build_conn(), event) == []
    end

    test "warn again when the reason changes, and after a day", %{conn: conn, event: event} do
      orphan(:secret_key, "sk_test_abc")
      assert [_line] = refused_log(conn, event)

      orphan(:webhook_secret, @secret)
      assert [line] = refused_log(build_conn(), event)
      assert line =~ "the API key can't be read"
      assert line =~ "the webhook signing secret can't be read"

      later = System.monotonic_time(:millisecond) + :timer.hours(24)
      warn = fn -> webhook_lines(fn -> UnreadableKeys.warn(:webhook, later) end) end
      assert [_line] = warn.()
      assert warn.() == []
    end

    test "warn again for the same reason after a delivery got through", %{event: event} do
      orphan(:secret_key, "sk_test_abc")
      assert [_line] = refused_log(build_conn(), event)

      store(:secret_key, "sk_test_abc")
      assert post_event(build_conn(), event).status == 200

      orphan(:secret_key, "sk_test_abc")
      assert [_line] = refused_log(build_conn(), event)
    end

    test "a burst of deliveries logs one line" do
      orphan(:secret_key, "sk_test_abc")

      lines =
        webhook_lines(fn ->
          1..20
          |> Task.async_stream(fn _n -> UnreadableKeys.warn(:webhook) end, max_concurrency: 20)
          |> Stream.run()
        end)

      assert length(lines) == 1
    end

    # The route is public: a request must not use up the sweep's warning.
    test "the webhook's warning and the sweep's don't silence each other", %{event: event} do
      orphan(:secret_key, "sk_test_abc")
      sweep = fn -> capture_log(fn -> ReconcileWorker.warn_unreadable() end) end

      assert [_line] = refused_log(build_conn(), event)
      assert sweep.() =~ "billing reconcile: skipped"

      UnreadableKeys.rearm(:webhook)
      assert [_line] = refused_log(build_conn(), event)
      refute sweep.() =~ "billing reconcile: skipped"
    end

    test "are not reported when the other secret is merely missing", %{conn: conn, event: event} do
      Billing.clear_billing_credentials!(Billing.ensure_settings!(), authorize?: false)
      store(:secret_key, "sk_test_abc")

      assert refused_log(conn, event) == []
    end
  end

  # Posts `event`, asserts the empty 404, and returns the endpoint's log lines.
  defp refused_log(conn, event) do
    webhook_lines(fn ->
      conn = post_event(conn, event)
      assert {conn.status, conn.resp_body} == {404, ""}
    end)
  end

  # The endpoint's own lines: other processes may log meanwhile.
  defp webhook_lines(fun) do
    log = capture_log(fun)
    refute log =~ "sk_test_abc"
    refute log =~ @secret

    log |> String.split("\n") |> Enum.filter(&(&1 =~ "billing webhook"))
  end

  defp store(secret, value) do
    Billing.store_billing_secret!(Billing.ensure_settings!(), secret, value, authorize?: false)
  end

  # As after a SECRET_KEY_BASE change without the re-encryption step.
  defp orphan(secret, value) do
    {_provider, _config, encrypted} = Billing.Settings.fields(secret)
    ciphertext = KilnCMS.Keys.Vault.encrypt(value, String.duplicate("another base", 8))
    Ash.Seed.update!(store(secret, value), %{encrypted => ciphertext})
  end

  describe "atomic record + enqueue (#2748)" do
    setup do
      on_exit(fn -> Application.delete_env(:kiln_cms, :billing_webhook_insert) end)
    end

    test "a failed enqueue leaves no row and answers 500; the retry succeeds end to end",
         %{conn: conn} do
      stub_subscription()
      u = member()
      m = membership(u, tier())
      event = checkout_event(m)

      # The seam: the enqueue fails inside `:receive`'s transaction.
      Application.put_env(:kiln_cms, :billing_webhook_insert, fn _changeset ->
        {:error, :pool_timeout}
      end)

      assert post_event(conn, event).status == 500
      assert event_rows() == [], "the row must roll back with the failed enqueue"
      assert event_jobs() == []

      # The provider's redelivery inserts fresh and is processed.
      Application.delete_env(:kiln_cms, :billing_webhook_insert)
      assert post_event(build_conn(), event).status == 200
      assert [%{status: :received}] = event_rows()
      assert [_one_job] = event_jobs()

      KilnCMS.DataCase.drain_oban()
      assert [%{status: :processed}] = event_rows()
      assert audiences_of(u.id) == [@gated]
    end

    test "recording the event creates its job in the same step", %{conn: conn} do
      m = membership(member(), tier())
      assert post_event(conn, checkout_event(m)).status == 200

      [row] = event_rows()
      assert [%{args: %{"webhook_event_id" => id}}] = event_jobs()
      assert id == row.id
    end

    test "the job is unique per event: two inserts make one job" do
      row_id = Ecto.UUID.generate()

      assert {:ok, first} = KilnCMS.Billing.WebhookWorker.enqueue(%{id: row_id})
      assert {:ok, second} = KilnCMS.Billing.WebhookWorker.enqueue(%{id: row_id})

      assert second.conflict?
      assert second.id == first.id
      assert length(event_jobs()) == 1
    end

    test "a job whose run is in flight does not block a fresh one (`:executing` is not unique)" do
      row_id = Ecto.UUID.generate()
      assert {:ok, first} = KilnCMS.Billing.WebhookWorker.enqueue(%{id: row_id})

      import Ecto.Query

      {1, _} =
        KilnCMS.Repo.update_all(from(j in Oban.Job, where: j.id == ^first.id),
          set: [state: "executing"]
        )

      assert {:ok, second} = KilnCMS.Billing.WebhookWorker.enqueue(%{id: row_id})
      refute second.conflict?
      assert second.id != first.id
    end

    test "the run timeout stays strictly below the stale-claim threshold" do
      assert KilnCMS.Billing.WebhookWorker.timeout(%Oban.Job{}) <
               Billing.WebhookEvent.reclaim_after_ms()
    end
  end

  describe "duplicate redelivery re-enqueues unsettled events (#2748)" do
    test "a duplicate of a `:received` event enqueues its job and is processed", %{conn: conn} do
      stub_subscription()
      u = member()
      m = membership(u, tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      # The first job is lost (e.g. a pre-fix row, or a purged queue).
      KilnCMS.Repo.delete_all(Oban.Job)
      assert event_jobs() == []

      assert post_event(build_conn(), event).status == 200
      assert [_job] = event_jobs()

      KilnCMS.DataCase.drain_oban()
      assert audiences_of(u.id) == [@gated]
      assert [%{status: :processed}] = event_rows()
    end

    test "a duplicate while the job is still pending adds no second job", %{conn: conn} do
      m = membership(member(), tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      assert post_event(build_conn(), event).status == 200
      assert length(event_jobs()) == 1
    end

    test "a duplicate of a `:failed` event re-enqueues", %{conn: conn} do
      stub_subscription()
      u = member()
      m = membership(u, tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()
      row = row_for(event["id"])
      set_status(row, :failed)
      KilnCMS.Repo.delete_all(Oban.Job)

      assert post_event(build_conn(), event).status == 200
      assert [_job] = event_jobs()
    end

    test "a duplicate of a `:processed` event enqueues nothing", %{conn: conn} do
      stub_subscription()
      m = membership(member(), tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()
      KilnCMS.Repo.delete_all(Oban.Job)

      assert post_event(build_conn(), event).status == 200
      assert event_jobs() == []
    end

    test "a duplicate of an `:ignored` event enqueues nothing", %{conn: conn} do
      event = %{
        "id" => "evt_orphan_#{System.unique_integer([:positive])}",
        "type" => "customer.subscription.deleted",
        "data" => %{"object" => %{"object" => "subscription", "id" => "sub_nobody"}}
      }

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()
      assert [%{status: :ignored}] = event_rows()
      KilnCMS.Repo.delete_all(Oban.Job)

      assert post_event(build_conn(), event).status == 200
      assert event_jobs() == []
    end

    test "a duplicate of a freshly claimed `:processing` event enqueues nothing", %{conn: conn} do
      m = membership(member(), tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      row = row_for(event["id"])
      Billing.claim_webhook_event!(row, actor: Billing.system())
      KilnCMS.Repo.delete_all(Oban.Job)

      assert post_event(build_conn(), event).status == 200
      assert event_jobs() == []
    end

    test "a duplicate of a stale `:processing` event re-enqueues", %{conn: conn} do
      m = membership(member(), tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      row = row_for(event["id"])
      Billing.claim_webhook_event!(row, actor: Billing.system())
      age(row, 11)
      KilnCMS.Repo.delete_all(Oban.Job)

      assert post_event(build_conn(), event).status == 200
      assert [_job] = event_jobs()
    end

    test "a duplicate whose re-enqueue fails answers 500", %{conn: conn} do
      m = membership(member(), tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      KilnCMS.Repo.delete_all(Oban.Job)

      Application.put_env(:kiln_cms, :billing_webhook_insert, fn _ -> {:error, :down} end)
      on_exit(fn -> Application.delete_env(:kiln_cms, :billing_webhook_insert) end)

      assert post_event(build_conn(), event).status == 500
    end
  end

  describe "stale `:processing` reclaim and crash settlement (#2748)" do
    test "a stale `:processing` claim is reclaimed by a retry", %{conn: conn} do
      stub_subscription()
      u = member()
      m = membership(u, tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      row = row_for(event["id"])

      # A worker claimed it and died: the row is `:processing` and old.
      Billing.claim_webhook_event!(row, actor: Billing.system())
      age(row, 11)

      assert :ok = perform(row)
      assert [%{status: :processed}] = event_rows()
      assert audiences_of(u.id) == [@gated]
    end

    test "a fresh `:processing` claim is still refused", %{conn: conn} do
      m = membership(member(), tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      row = row_for(event["id"])
      Billing.claim_webhook_event!(row, actor: Billing.system())
      age(row, 9)

      assert {:cancel, :already_claimed} = perform(row)
      assert [%{status: :processing}] = event_rows()
    end

    test "two concurrent reclaims: exactly one wins", %{conn: conn} do
      m = membership(member(), tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      row = row_for(event["id"])
      Billing.claim_webhook_event!(row, actor: Billing.system())
      age(row, 11)

      results =
        1..2
        |> Task.async_stream(
          fn _ -> Billing.claim_webhook_event(row, actor: Billing.system()) end,
          max_concurrency: 2
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert [_winner] = Enum.filter(results, &match?({:ok, _}, &1))

      assert [{:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}}] =
               Enum.filter(results, &match?({:error, _}, &1))
    end

    test "an exception inside the transition settles `:failed`; the retry succeeds", %{conn: conn} do
      u = member()
      m = membership(u, tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      row = row_for(event["id"])

      KilnCMS.StubBillingProvider.put(:subscription, {:raise, "provider exploded"})
      # What was raised, never its message: that can quote the request.
      assert {:error, {:exception, "RuntimeError"}} = perform(row)
      assert [%{status: :failed, error: error}] = event_rows()
      assert error =~ "RuntimeError"
      refute error =~ "provider exploded"
      assert audiences_of(u.id) == []

      stub_subscription()
      assert :ok = perform(row)
      assert [%{status: :processed}] = event_rows()
      assert audiences_of(u.id) == [@gated]
    end

    test "a throw inside the transition settles `:failed` too", %{conn: conn} do
      m = membership(member(), tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      row = row_for(event["id"])

      KilnCMS.StubBillingProvider.put(:subscription, {:throw, :nope})
      assert {:error, {:throw, _}} = perform(row)
      assert [%{status: :failed}] = event_rows()
    end

    test "replaying a reclaimed event whose transition already committed appends a second audit row",
         %{conn: conn} do
      # Documented, accepted behavior (deferred to #2749's ordering guard): a
      # worker that dies after the membership transition but before settling
      # leaves a stale `:processing` row, and the reclaim re-applies it.
      # Access itself is not double-granted.
      stub_subscription()
      u = member()
      m = membership(u, tier())
      event = checkout_event(m)

      assert post_event(conn, event).status == 200
      KilnCMS.DataCase.drain_oban()
      row = row_for(event["id"])
      assert length(membership_events(m.id)) == 1

      set_status(row, :processing)
      age(row, 11)

      assert :ok = perform(row)
      assert audiences_of(u.id) == [@gated]
      assert length(membership_events(m.id)) == 2
    end
  end
end
