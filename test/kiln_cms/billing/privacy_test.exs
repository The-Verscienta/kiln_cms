defmodule KilnCMS.Billing.PrivacyTest do
  @moduledoc """
  The privacy surface for paid memberships (#337 Phase 2 × #212): GDPR export,
  erasure, and the staging scrub.

  Two properties carry the weight:

    * erasure must leave nothing that can **re-grant** access — a late webhook or
      the nightly reconcile would otherwise recompute entitlements for a
      tombstoned account;
    * the staging scrub must leave no **live external reference**, so a clone can
      never act on a real payment account.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Organization
  alias KilnCMS.Accounts.User
  alias KilnCMS.Billing
  alias KilnCMS.CMS.Audiences
  alias KilnCMS.SystemActor
  alias KilnCMS.Test.ShadowTable

  @gated hd(Audiences.gated())

  defp default_org_id, do: Accounts.default_org_id()

  defp user(attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "priv-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :viewer
        },
        attrs
      )
    )
  end

  defp admin do
    user(%{
      email: "priv-admin-#{System.unique_integer([:positive])}@example.com",
      role: :admin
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

  defp membership(u, t, attrs \\ %{}, org_id \\ nil) do
    Ash.Seed.seed!(
      Billing.Membership,
      Map.merge(
        %{
          org_id: org_id || default_org_id(),
          user_id: u.id,
          tier_id: t.id,
          status: :active,
          provider_customer_id: "cus_#{System.unique_integer([:positive])}",
          provider_subscription_id: "sub_#{System.unique_integer([:positive])}"
        },
        attrs
      )
    )
  end

  describe "GDPR export" do
    test "includes memberships with their provider identifiers" do
      # The ids are identifiers a subprocessor holds about this person, so
      # Art. 15/20 covers them — and they let the subject exercise rights
      # against the provider directly.
      u = user()
      m = membership(u, tier())

      export = Accounts.export_user_data(u)

      assert [entry] = export.memberships
      assert entry.status == :active
      assert entry.provider_customer_id == m.provider_customer_id
      assert entry.provider_subscription_id == m.provider_subscription_id
    end

    test "is empty for a user with no memberships" do
      assert Accounts.export_user_data(user()).memberships == []
    end

    test "spans organizations" do
      # The export answers "what do you hold about me" for the whole instance,
      # not just the host the request arrived on.
      other =
        Ash.Seed.seed!(Organization, %{
          name: "Other",
          slug: "o-#{System.unique_integer([:positive])}"
        })

      u = user()

      membership(u, tier())
      membership(u, tier(other.id), %{}, other.id)

      assert length(Accounts.export_user_data(u).memberships) == 2
    end

    test "carries no secret material" do
      u = user()
      membership(u, tier())

      refute inspect(Accounts.export_user_data(u)) =~ "sk_"
      refute inspect(Accounts.export_user_data(u)) =~ "whsec_"
    end
  end

  describe "erasure" do
    test "clears audiences — a tombstoned account keeps no access" do
      # This was a pre-existing gap: credentials were destroyed while access
      # survived. It matters more now a paid membership can grant an audience.
      u = user(%{audiences: [@gated]})

      {:ok, erased} = Accounts.anonymize_user(u, actor: admin())

      assert erased.audiences == []
    end

    test "cancels memberships and drops provider identifiers" do
      u = user()
      m = membership(u, tier())

      {:ok, _erased} = Accounts.anonymize_user(u, actor: admin())

      {:ok, reloaded} = Billing.get_membership(m.id, authorize?: false, tenant: m.org_id)

      assert reloaded.status == :canceled
      refute reloaded.provider_customer_id
      refute reloaded.provider_subscription_id
    end

    test "a recompute after erasure cannot re-grant" do
      # The property that matters: a late webhook or the nightly reconcile must
      # not resurrect entitlements for an erased account.
      u = user()
      membership(u, tier())

      {:ok, _delta} = Billing.Entitlements.recompute(u.id)
      {:ok, user} = Accounts.get_user(u.id, authorize?: false)
      assert user.audiences == [@gated]

      {:ok, _erased} = Accounts.anonymize_user(u, actor: admin())

      {:ok, _delta} = Billing.Entitlements.recompute(u.id)
      {:ok, after_erasure} = Accounts.get_user(u.id, authorize?: false)

      assert after_erasure.audiences == []
    end

    test "keeps the membership row so the audit trail stays intact" do
      u = user()
      m = membership(u, tier())

      {:ok, _erased} = Accounts.anonymize_user(u, actor: admin())

      assert {:ok, %{}} = Billing.get_membership(m.id, authorize?: false, tenant: m.org_id)
    end

    @tag :console_host_declared
    test "spans organizations" do
      other =
        Ash.Seed.seed!(Organization, %{
          name: "Other",
          slug: "o-#{System.unique_integer([:positive])}"
        })

      u = user()

      here = membership(u, tier())
      there = membership(u, tier(other.id), %{}, other.id)

      {:ok, _erased} = Accounts.anonymize_user(u, actor: admin())

      for m <- [here, there] do
        {:ok, reloaded} = Billing.get_membership(m.id, authorize?: false, tenant: m.org_id)
        refute reloaded.provider_subscription_id
      end
    end

    test "the membership anonymize action is system-only" do
      u = user()
      m = membership(u, tier())

      assert {:error, %Ash.Error.Forbidden{}} =
               Billing.anonymize_membership_row(m, actor: admin(), tenant: m.org_id)
    end
  end

  # A refused cancellation used to be dropped, so an erasure could report
  # success and leave the tombstone an active membership and the provider's
  # identifiers (#3991).
  describe "erasure fails closed (#3991)" do
    setup do
      u = user()
      m = membership(u, tier(), %{note: "comped for the gala"})

      {:ok, key} =
        Accounts.mint_api_key(u.id, "ci", DateTime.add(DateTime.utc_now(), 1, :day),
          authorize?: false
        )

      %{admin: admin(), subject: u, membership: m, key: key}
    end

    test "a refused read fails and rolls back the erasure", ctx do
      # `nil` holds no grant. Under the default `:filter` it would read `[]`.
      log = refute_erased(ctx, &Billing.with_actor(nil, &1))

      assert log =~ "billing could not read the memberships to anonymize"
      assert_erases(ctx)
    end

    test "a failed read fails and rolls back the erasure", ctx do
      make_readable = ShadowTable.unreadable_membership!(ctx.membership.id)
      log = refute_erased(ctx, & &1.(), make_readable)

      assert log =~ "billing could not read the memberships to anonymize"
      assert_erases(ctx)
    end

    test "a refused update fails and rolls back the erasure", ctx do
      # `:accounts` may read a membership and may not anonymize one.
      log = refute_erased(ctx, &Billing.with_actor(SystemActor.new(:accounts), &1))

      assert log =~ "billing anonymize_membership failed for org #{ctx.membership.org_id}"
      assert_erases(ctx)
    end

    # The erasure's later billing step needs the same grant, so the test above
    # would come back an error without this. A grant lost for `:anonymize`
    # alone has only this to stop it.
    test "anonymize_membership/1 raises when refused, rather than answering :ok", ctx do
      capture_log(fn ->
        assert_raise Ash.Error.Forbidden, fn ->
          Billing.with_actor(SystemActor.new(:accounts), fn ->
            Billing.anonymize_membership(ctx.membership)
          end)
        end
      end)

      assert reload(ctx.membership).status == :active
    end

    test "a failed update fails and rolls back the erasure", ctx do
      ShadowTable.shadow!("billing_memberships", "status <> 'canceled'")
      # Still shadowed when it checks: the erasure's writes went to the copy.
      log = refute_erased(ctx, & &1.())
      ShadowTable.unshadow!()

      assert log =~
               "billing anonymize_membership failed for org #{ctx.membership.org_id}: " <>
                 "rolled back (Ash.Error."

      assert_erases(ctx)
    end

    @tag :console_host_declared
    test "the first failure stops the loop, and no site's membership is changed", ctx do
      other =
        Ash.Seed.seed!(Organization, %{
          name: "Other",
          slug: "o-#{System.unique_integer([:positive])}"
        })

      there = membership(ctx.subject, tier(other.id), %{}, other.id)

      log = refute_erased(ctx, &Billing.with_actor(SystemActor.new(:accounts), &1))

      assert length(Regex.scan(~r/billing anonymize_membership failed for org/, log)) == 1
      assert reload(there).provider_subscription_id == there.provider_subscription_id

      assert_erases(ctx)
      assert reload(there).status == :canceled
      refute reload(there).provider_subscription_id
    end

    # Runs the erasure inside `wrap`, which makes it fail, then checks that
    # nothing it does was kept. `restore` undoes the failure first, where the
    # rows could not be read back otherwise. Returns the log.
    defp refute_erased(ctx, wrap, restore \\ fn -> :ok end) do
      {result, log} =
        with_log(fn ->
          wrap.(fn -> Accounts.anonymize_user(ctx.subject, actor: ctx.admin) end)
        end)

      restore.()

      assert {:error, _error} = result

      account = Accounts.get_user!(ctx.subject.id, authorize?: false)
      assert account.anonymized_at == nil
      assert to_string(account.email) == to_string(ctx.subject.email)

      # Revoked earlier in the same after_action, so rolled back with it.
      assert Accounts.get_api_key!(ctx.key.id, authorize?: false).revoked_at == nil

      kept = reload(ctx.membership)
      assert kept.status == :active
      assert kept.provider_customer_id == ctx.membership.provider_customer_id
      assert kept.provider_subscription_id == ctx.membership.provider_subscription_id

      refute_personal_data(log, ctx)
      log
    end

    defp refute_personal_data(log, ctx) do
      for value <- [
            to_string(ctx.subject.email),
            ctx.membership.provider_customer_id,
            ctx.membership.provider_subscription_id,
            ctx.membership.note
          ] do
        refute log =~ value
      end
    end

    defp assert_erases(ctx) do
      assert {:ok, %{anonymized_at: %DateTime{}}} =
               Accounts.anonymize_user(ctx.subject, actor: ctx.admin)

      assert %{
               status: :canceled,
               provider_customer_id: nil,
               provider_subscription_id: nil,
               note: nil
             } = reload(ctx.membership)

      assert Accounts.get_api_key!(ctx.key.id, authorize?: false).revoked_at
    end

    defp reload(m), do: Billing.get_membership!(m.id, authorize?: false, tenant: m.org_id)
  end

  describe "staging scrub" do
    setup do
      settings = Billing.ensure_settings!()

      {:ok, settings} =
        Billing.store_billing_secret(settings, :secret_key, "sk_live_REAL", authorize?: false)

      {:ok, _settings} =
        Billing.store_billing_secret(settings, :webhook_secret, "whsec_REAL", authorize?: false)

      :ok
    end

    test "purges payment credentials" do
      assert Billing.configured?()

      KilnCMS.Staging.Scrub.run([])

      refute Billing.get_settings()
      refute Billing.configured?()
    end

    test "severs live provider references on memberships" do
      u = user()
      m = membership(u, tier())

      summary = KilnCMS.Staging.Scrub.run([])

      {:ok, reloaded} = Billing.get_membership(m.id, authorize?: false, tenant: m.org_id)

      refute reloaded.provider_customer_id
      refute reloaded.provider_subscription_id
      assert is_integer(summary.memberships_scrubbed)
    end

    # An account erased earlier is not erased again, so its memberships are
    # this step's to clean, with or without a provider id.
    test "cancels an already erased account's comped membership and clears its note" do
      erased = user(%{anonymized_at: DateTime.utc_now()})
      comped = %{status: :comped, provider_customer_id: nil, provider_subscription_id: nil}

      noted = membership(erased, tier(), Map.put(comped, :note, "Jane's sister"))
      bare = membership(erased, tier(), comped)
      canceled = membership(erased, tier(), %{comped | status: :canceled} |> Map.put(:note, "x"))

      assert KilnCMS.Staging.Scrub.run([]).memberships_scrubbed == 3

      for m <- [noted, bare, canceled] do
        assert {:ok, %{status: :canceled, note: nil}} =
                 Billing.get_membership(m.id, authorize?: false, tenant: m.org_id)
      end

      assert KilnCMS.Staging.Scrub.run([]).memberships_scrubbed == 0
    end

    test "a note alone is cleared without canceling the membership" do
      # No account behind it, so nothing says the owner is erased.
      m =
        membership(%{id: Ecto.UUID.generate()}, tier(), %{
          status: :comped,
          provider_customer_id: nil,
          provider_subscription_id: nil,
          note: "Jane's sister"
        })

      assert KilnCMS.Staging.Scrub.run([]).memberships_scrubbed == 1

      assert {:ok, %{status: :comped, note: nil}} =
               Billing.get_membership(m.id, authorize?: false, tenant: m.org_id)
    end

    test "deactivates tiers and tombstones their price pointers" do
      t = tier()

      KilnCMS.Staging.Scrub.run([])

      {:ok, reloaded} = Billing.get_tier(t.id, authorize?: false, tenant: default_org_id())

      refute reloaded.active
      refute reloaded.provider_price_id == t.provider_price_id
      assert reloaded.provider_price_id =~ "scrubbed_"
    end

    test "several tiers in one org do not collide on the unique price index" do
      # `provider_price_id` is NOT NULL with a per-org unique index, so the
      # tombstone has to be unique per row.
      tier()
      tier()

      assert %{tiers_deactivated: count} = KilnCMS.Staging.Scrub.run([])
      assert count >= 2
    end

    test "purges recorded webhook events — their payloads carry customer PII" do
      Billing.receive_webhook_event(
        %{
          provider: :stripe,
          provider_event_id: "evt_scrub_#{System.unique_integer([:positive])}",
          type: "checkout.session.completed",
          payload: %{"customer_email" => "real@example.com"}
        },
        authorize?: false
      )

      summary = KilnCMS.Staging.Scrub.run([])

      assert summary.billing_events_purged >= 1
      assert Billing.recent_webhook_events!(authorize?: false) == []
    end

    test "reports every new key in its summary" do
      summary = KilnCMS.Staging.Scrub.run([])

      for key <- [
            :billing_settings_purged,
            :billing_events_purged,
            :backup_runs_purged,
            :backup_schedules_disabled,
            :memberships_scrubbed,
            :tiers_deactivated
          ] do
        assert Map.has_key?(summary, key), "summary is missing #{key}"
      end
    end
  end
end
