defmodule KilnCMS.Accounts.ErasureErrorsTest do
  @moduledoc """
  What a failed erasure says (#4018): `Accounts.anonymize_user/2` returns
  `{:error, _}` whatever the failing step raised or threw, naming the step and
  the kind of error, and neither the error nor the log quotes a row.

  Each marker is a value of the row the write failed on, in a failure whose
  Postgres message quotes it (`KilnCMS.Test.ShadowTable`).
  """
  use KilnCMS.DataCase, async: true

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.ErasureFailed
  alias KilnCMS.Accounts.Token
  alias KilnCMS.Accounts.User
  alias KilnCMS.Billing
  alias KilnCMS.Repo
  alias KilnCMS.Test.ShadowTable

  defp marker, do: "marker-#{System.unique_integer([:positive])}"

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "erasure-errors-#{System.unique_integer([:positive])}@example.com",
          hashed_password: "not-a-real-hash",
          confirmed_at: DateTime.utc_now(),
          name: "Someone",
          role: role
        },
        attrs
      )
    )
  end

  defp token_for(user) do
    Ash.Seed.seed!(Token, %{
      jti: "jti-#{System.unique_integer([:positive])}",
      subject: AshAuthentication.user_to_subject(user),
      purpose: "user",
      expires_at: DateTime.add(DateTime.utc_now(), 7, :day)
    })
  end

  defp paid_membership(user, attrs) do
    n = System.unique_integer([:positive])

    tier =
      Billing.create_tier!(
        %{
          name: "Errors tier",
          slug: "errors-tier-#{n}",
          audience: hd(KilnCMS.CMS.Audiences.gated()),
          provider_price_id: "price_#{n}"
        },
        authorize?: false,
        tenant: Accounts.default_org_id()
      )

    Ash.Seed.seed!(
      Billing.Membership,
      Map.merge(
        %{
          org_id: Accounts.default_org_id(),
          user_id: user.id,
          tier_id: tier.id,
          status: :active
        },
        attrs
      )
    )
  end

  # Runs the erasure and returns the `ErasureFailed` it came back with and what
  # was logged, having checked that neither quotes `marker` and that the token
  # revoked by the first step was rolled back too.
  defp failed_erasure(ctx, marker, wrap \\ & &1.()) do
    token = token_for(ctx.subject)

    {result, log} =
      with_log(fn -> wrap.(fn -> Accounts.anonymize_user(ctx.subject, actor: ctx.admin) end) end)

    assert {:error, error} = result
    for text <- [inspect(error), Exception.message(error), log], do: refute(text =~ marker)
    assert %ErasureFailed{} = failed = ErasureFailed.find(error)
    assert Exception.message(error) =~ "step #{failed.step} failed (#{failed.error})"

    assert log =~
             "account erasure failed at step #{failed.step} for account #{ctx.subject.id}: " <>
               failed.error

    # Raw, since some of these make the row unreadable through Ash.
    assert %{rows: [[nil]]} =
             Repo.query!("SELECT anonymized_at FROM users WHERE id = $1", [
               Ecto.UUID.dump!(ctx.subject.id)
             ])

    assert Ash.get!(Token, token.jti, authorize?: false).purpose == "user"

    {failed, log}
  end

  setup do
    %{admin: user(:admin), subject: user(:editor)}
  end

  describe "a step after the account's row is written" do
    test "a foreign exception (a raw query's) is returned, not raised", ctx do
      marker = marker()

      Repo.insert!(%Oban.Job{
        queue: "mail",
        worker: "KilnCMS.Mail.DeliveryWorker",
        state: "completed",
        args: %{"to" => ["Someone", to_string(ctx.subject.email)], "subject" => marker}
      })

      ShadowTable.shadow!("oban_jobs", "queue <> 'mail' OR jsonb_exists(args, 'to')")
      {failed, log} = failed_erasure(ctx, marker)

      assert failed.step == :mail
      # Where it failed, as the message that would say so is not logged.
      assert log =~ "KilnCMS.Mail.forget_recipient/2"

      assert failed.error =~
               ~r/^Postgrex.Error: check_violation, constraint \w+, table oban_jobs$/
    end

    test "a failed Ash write (a rollback, which throws) names its step", ctx do
      marker = marker()
      paid_membership(ctx.subject, %{provider_customer_id: marker})
      ShadowTable.shadow_refusing!("billing_memberships", "UPDATE", "provider_customer_id")
      {failed, log} = failed_erasure(ctx, marker)

      assert failed.step == :cancel_memberships
      assert failed.error == "rolled back (Ash.Error.Unknown.UnknownError)"
      assert log =~ "billing anonymize_membership failed for org"
    end

    test "a refused sweep names its step", ctx do
      {failed, _log} =
        failed_erasure(ctx, marker(), fn erase -> KilnCMS.History.with_actor(nil, erase) end)

      assert failed.step == :history
      assert failed.error == "rolled back (Ash.Error.Forbidden.Policy)"
    end
  end

  describe "before the account's row is written" do
    test "a failed lock names its step", ctx do
      ShadowTable.shadow!("users")
      Repo.query!("ALTER TABLE pg_temp.users RENAME COLUMN confirmed_at TO gone")
      {failed, _log} = failed_erasure(ctx, marker())

      assert failed.step == :lock_account
      assert failed.error =~ "Postgrex.Error: undefined_column"
    end

    test "a failed read of the account names its step", ctx do
      marker = marker()
      ShadowTable.shadow!("users")
      # A string where the column's type wants a map: no release can load it.
      Repo.query!("UPDATE pg_temp.users SET field_grants = to_jsonb($1::text)", [marker])
      {failed, _log} = failed_erasure(ctx, marker)

      assert failed.step == :clear_totp
      assert failed.error == "rolled back (Ash.Error.Unknown.UnknownError)"
    end
  end

  describe "the write of the account's row" do
    test "a failure is the :account_row step", ctx do
      marker = marker()
      ctx = %{ctx | subject: user(:editor, %{editable_types: [marker]})}
      ShadowTable.shadow_not_null!("users", "name")
      {failed, _log} = failed_erasure(ctx, marker)

      assert failed.step == :account_row
      assert failed.error == "rolled back (Ash.Error.Unknown.UnknownError)"
    end

    test "a refusal keeps its own error: the tombstone's address is taken", ctx do
      user(:viewer, %{email: "anonymized-#{ctx.subject.id}@deleted.invalid"})

      assert {:error, %Ash.Error.Invalid{} = error} =
               Accounts.anonymize_user(ctx.subject, actor: ctx.admin)

      assert Exception.message(error) =~ "has already been taken"
      refute ErasureFailed.find(error)
    end

    # The changeset is built while a second admin stands, so only
    # `GuardLastAdmin`'s recount, inside the transaction, can refuse it.
    test "a refusal keeps its own error: the last admin, on the recount", ctx do
      spare = user(:admin)
      changeset = Ash.Changeset.for_update(ctx.admin, :anonymize, %{}, actor: ctx.admin)
      assert changeset.valid?
      Ash.Seed.update!(spare, %{role: :viewer})

      {result, log} = with_log(fn -> Ash.update(changeset) end)

      assert {:error, %Ash.Error.Invalid{errors: [refused]} = error} = result
      assert Exception.message(error) =~ "no admin"
      assert refused.message == KilnCMS.Accounts.Validations.NotLastAdmin.error()[:message]
      refute ErasureFailed.find(error)
      # By id: other async tests' failed erasures land in this log too.
      refute log =~ ~r/account erasure failed at step \w+ for account #{ctx.admin.id}/
    end
  end

  # Called on their own they still raise; inside an erasure `AnonymizeUser`
  # answers for them. Either way their own log line quotes nothing.
  describe "a sweep's own log line" do
    alias KilnCMS.Billing.MembershipEvent
    alias KilnCMS.CMS.SavedViews
    alias KilnCMS.History
    alias KilnCMS.Newsletter
    alias KilnCMS.Notifications
    alias KilnCMS.Security

    defp org_id, do: Accounts.default_org_id()

    defp notification(user, attrs) do
      Notifications.record_notification!(
        Map.merge(
          %{
            user_id: user.id,
            event: :comment_mention,
            content_type: "page",
            content_id: Ash.UUID.generate(),
            title: "A draft"
          },
          attrs
        ),
        tenant: org_id()
      )
    end

    defp assert_quiet_failure(marker, line, sweep) do
      log =
        capture_log(fn ->
          assert_raise RuntimeError, fn -> sweep.() end
        end)

      refute log =~ marker
      assert log =~ "#{line}: Ash.Error.Unknown.UnknownError"
    end

    test "content history", ctx do
      marker = marker()

      Ash.Seed.seed!(History.DocumentEvent, %{
        document_type: :page,
        document_id: Ash.UUID.generate(),
        seq: 1,
        kind: :snapshot,
        payload: %{"blocks" => [], "title" => marker},
        actor_id: ctx.subject.id
      })

      ShadowTable.shadow_refusing!("document_events", "UPDATE", "payload")

      assert_quiet_failure(marker, "anonymize_actor failed for org #{org_id()}", fn ->
        History.anonymize_actor(ctx.subject.id)
      end)
    end

    test "paid membership events", ctx do
      marker = marker()
      membership = paid_membership(ctx.subject, %{})

      Ash.Seed.seed!(MembershipEvent, %{
        org_id: org_id(),
        membership_id: membership.id,
        user_id: ctx.subject.id,
        actor_id: ctx.subject.id,
        kind: :activated,
        to_status: :active,
        note: marker
      })

      ShadowTable.shadow_refusing!("billing_membership_events", "UPDATE", "note")

      assert_quiet_failure(marker, "billing anonymize_actor failed for org #{org_id()}", fn ->
        Billing.anonymize_actor(ctx.subject.id)
      end)
    end

    test "notifications the account caused", ctx do
      marker = marker()
      notification(ctx.admin, %{actor_id: ctx.subject.id, actor_name: marker})
      ShadowTable.shadow_refusing!("notifications", "UPDATE", "actor_name")

      assert_quiet_failure(
        marker,
        "notification anonymize_actor failed for org #{org_id()}",
        fn ->
          Notifications.anonymize_actor(ctx.subject.id)
        end
      )
    end

    test "notifications the account received", ctx do
      marker = marker()
      notification(ctx.subject, %{title: marker})
      ShadowTable.shadow_refusing!("notifications", "DELETE", "title")

      assert_quiet_failure(
        marker,
        "notification forget_recipient failed for org #{org_id()}",
        fn -> Notifications.forget_recipient(ctx.subject.id) end
      )
    end

    test "the sites' security logs and the instance's", ctx do
      marker = marker()

      for {resource, attrs} <- [
            {Security.Event, %{org_id: org_id(), type: :sign_in}},
            {Security.InstanceEvent, %{type: hd(Security.InstanceEvent.types())}}
          ] do
        Ash.Seed.seed!(
          resource,
          Map.merge(attrs, %{actor_id: ctx.subject.id, actor_label: marker})
        )
      end

      ShadowTable.shadow_refusing!("security_events", "UPDATE", "actor_label")
      ShadowTable.shadow_refusing!("instance_security_events", "UPDATE", "actor_label")

      log =
        capture_log(fn ->
          assert_raise RuntimeError, fn -> Security.anonymize_actor(ctx.subject.id) end
        end)

      refute log =~ marker

      for log_name <- ["org #{org_id()}", "the instance log"] do
        assert log =~
                 "security anonymize_actor failed for #{log_name}: Ash.Error.Unknown.UnknownError"
      end
    end

    test "private saved views", ctx do
      marker = marker()

      Ash.Seed.seed!(KilnCMS.CMS.SavedView, %{
        owner_id: ctx.subject.id,
        org_id: org_id(),
        name: marker,
        params: %{},
        shared: false
      })

      ShadowTable.shadow_refusing!("saved_views", "DELETE", "name")

      assert_quiet_failure(
        marker,
        "saved view forget_private_views failed for org #{org_id()}",
        fn -> SavedViews.forget_private_views(ctx.subject.id, [org_id()]) end
      )
    end

    test "newsletter subscriptions", ctx do
      marker = marker()

      Newsletter.link_member_subscriber!(ctx.subject.id, %{email: "#{marker}@example.com"},
        authorize?: false,
        tenant: org_id()
      )

      ShadowTable.shadow_refusing!("newsletter_subscribers", "DELETE", "email")

      assert_quiet_failure(marker, "newsletter forget_member failed for org #{org_id()}", fn ->
        Newsletter.forget_member(ctx.subject.id, [org_id()])
      end)
    end
  end
end
