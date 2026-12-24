defmodule KilnCMS.Accounts.RegistrationBulkRejectTest do
  @moduledoc """
  Bulk rejection of registrations (#2515, `Registrations.bulk_reject/3`): the
  selected rows, or every unconfirmed row older than N days, one transaction
  per row through `OrgMembership.:reject_registration`, by a standing admin
  of the site only. The console is `KilnCMSWeb.RegistrationApprovalTest`.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.ErasureFailed
  alias KilnCMS.Accounts.Errors.ErasureRefused
  alias KilnCMS.Accounts.Errors.RegistrationRefused
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.Registrations
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Test.ShadowTable

  @moduletag :capture_log

  defp uniq, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "bulk-#{uniq()}@example.com",
          hashed_password: "not-a-real-hash",
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp member!(user, org_id, role, attrs \\ %{}) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{user_id: user.id, organization_id: org_id, role: role}, attrs)
    )
  end

  # A waiting applicant; `days_ago` backdates the registration.
  defp applicant(org_id, opts \\ []) do
    confirmed_at = if Keyword.get(opts, :confirmed?, false), do: DateTime.utc_now()
    inserted_at = DateTime.add(DateTime.utc_now(), -Keyword.get(opts, :days_ago, 0) * 86_400)
    applicant = user(:viewer, %{confirmed_at: confirmed_at})

    row =
      member!(applicant, org_id, :viewer, %{
        status: :pending,
        created_account: true,
        inserted_at: inserted_at
      })

    {applicant, row}
  end

  defp reload(row),
    do: Accounts.get_org_membership!(row.user_id, row.organization_id, authorize?: false)

  defp status(row), do: reload(row).status

  defp rejections(org_id) do
    Security.list_events!(actor: user(:admin), tenant: org_id, page: [limit: 500])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :registration_rejected))
  end

  setup do
    site = org("bulk")
    site_admin = user(:viewer)
    member!(site_admin, site.id, :admin)
    %{site: site, site_admin: site_admin}
  end

  describe "selected rows" do
    test "rejects them, confirmed or not, each audited with bulk", ctx do
      {_a, confirmed} = applicant(ctx.site.id, confirmed?: true)
      {_b, unconfirmed} = applicant(ctx.site.id)
      {_c, left} = applicant(ctx.site.id)

      assert {:ok, result} =
               Registrations.bulk_reject(ctx.site, {:ids, [confirmed.id, unconfirmed.id]},
                 actor: ctx.site_admin
               )

      assert %{rejected: 2, kept: 2, erased: 0, skipped: 0, more?: false} = result
      assert status(confirmed) == :rejected
      assert status(unconfirmed) == :rejected
      assert status(left) == :pending

      events = rejections(ctx.site.id)
      assert length(events) == 2
      assert Enum.all?(events, &(&1.metadata == %{"outcome" => "kept", "bulk" => true}))
    end

    test "skips ids that are not waiting on this site", ctx do
      other = org("bulk-other")
      {_a, foreign} = applicant(other.id)
      {_b, own} = applicant(ctx.site.id)
      {_c, decided} = applicant(ctx.site.id)
      {:ok, _} = Accounts.reject_registration(decided, %{}, actor: ctx.site_admin)

      assert {:ok, %{rejected: 1, skipped: 3}} =
               Registrations.bulk_reject(
                 ctx.site,
                 {:ids, [own.id, foreign.id, decided.id, "not-a-uuid", Ash.UUID.generate()]},
                 actor: ctx.site_admin
               )

      assert status(own) == :rejected
      assert status(foreign) == :pending
    end

    test "an ordinary rejection carries no bulk marker", ctx do
      {_a, row} = applicant(ctx.site.id)
      {:ok, _} = Accounts.reject_registration(row, %{}, actor: ctx.site_admin)
      assert [%{metadata: %{"outcome" => "kept"} = metadata}] = rejections(ctx.site.id)
      refute Map.has_key?(metadata, "bulk")
    end
  end

  describe "unconfirmed rows older than N days" do
    test "never a confirmed row, nor a newer one", ctx do
      {_a, old_unconfirmed} = applicant(ctx.site.id, days_ago: 10)
      {_b, old_confirmed} = applicant(ctx.site.id, days_ago: 10, confirmed?: true)
      {_c, new_unconfirmed} = applicant(ctx.site.id, days_ago: 1)

      assert {:ok, %{rejected: 1, skipped: 0, more?: false}} =
               Registrations.bulk_reject(ctx.site, {:unconfirmed_older_than, 7},
                 actor: ctx.site_admin
               )

      assert status(old_unconfirmed) == :rejected
      assert status(old_confirmed) == :pending
      assert status(new_unconfirmed) == :pending
    end

    # The run's read chose the row; the applicant confirmed before its turn.
    # The flag it sets makes the action re-check under the account's lock.
    test "an applicant who confirmed since the read is left waiting", ctx do
      {applicant, row} = applicant(ctx.site.id, days_ago: 10)
      Ash.Seed.update!(applicant, %{confirmed_at: DateTime.utc_now()})

      assert {:error, error} =
               Accounts.reject_registration(row, %{},
                 actor: ctx.site_admin,
                 context: %{require_unconfirmed: true, registration_bulk: true}
               )

      assert RegistrationRefused.reason(error) == :confirmed
      assert status(row) == :pending
      assert rejections(ctx.site.id) == []
    end

    test "at most bulk_cap rows a run, oldest first, and says more are waiting", ctx do
      rows =
        for n <- 1..(Registrations.bulk_cap() + 2) do
          {_a, row} = applicant(ctx.site.id, days_ago: 400 - n)
          row
        end

      assert {:ok, %{rejected: rejected, more?: true}} =
               Registrations.bulk_reject(ctx.site, {:unconfirmed_older_than, 7},
                 actor: ctx.site_admin
               )

      assert rejected == Registrations.bulk_cap()
      assert rows |> Enum.take(-2) |> Enum.map(&status/1) == [:pending, :pending]
    end

    test "erases when the site does and the confirmation said so", ctx do
      CMS.save_site_registration!(
        %{approval_required: true, rejected_accounts: :erase_unconfirmed},
        actor: user(:admin),
        tenant: ctx.site.id
      )

      {applicant, _row} = applicant(ctx.site.id, days_ago: 10)

      assert {:ok, %{rejected: 1, erased: 1, kept: 0}} =
               Registrations.bulk_reject(ctx.site, {:unconfirmed_older_than, 7},
                 actor: ctx.site_admin,
                 erase?: true
               )

      assert %{anonymized_at: %DateTime{}} = Accounts.get_user!(applicant.id, authorize?: false)
    end

    # #4018: one account's failed erasure rolls back its own rejection only.
    test "a failed erasure leaves its row waiting, and the run goes on", ctx do
      CMS.save_site_registration!(
        %{approval_required: true, rejected_accounts: :erase_unconfirmed},
        actor: user(:admin),
        tenant: ctx.site.id
      )

      {first, first_row} = applicant(ctx.site.id, days_ago: 12)
      {stuck, stuck_row} = applicant(ctx.site.id, days_ago: 11)
      {last, last_row} = applicant(ctx.site.id, days_ago: 10)

      # A finished mail job of the one account's, which the erasure can't change.
      Repo.insert!(%Oban.Job{
        queue: "mail",
        worker: "KilnCMS.Mail.DeliveryWorker",
        state: "completed",
        args: %{"to" => ["Someone", to_string(stuck.email)]}
      })

      ShadowTable.shadow!("oban_jobs", "queue <> 'mail' OR jsonb_exists(args, 'to')")

      assert {:ok, %{rejected: 2, erased: 2, skipped: 1, erasure_refused: 1}} =
               Registrations.bulk_reject(ctx.site, {:unconfirmed_older_than, 7},
                 actor: ctx.site_admin,
                 erase?: true
               )

      assert Enum.map([first_row, stuck_row, last_row], &status/1) ==
               [:rejected, :pending, :rejected]

      assert [%DateTime{}, nil, %DateTime{}] =
               Enum.map(
                 [first, stuck, last],
                 &Accounts.get_user!(&1.id, authorize?: false).anonymized_at
               )
    end

    test "days outside 1..bulk_max_days raise", ctx do
      for days <- [0, Registrations.bulk_max_days() + 1] do
        assert_raise ArgumentError, fn ->
          Registrations.bulk_reject(ctx.site, {:unconfirmed_older_than, days},
            actor: ctx.site_admin
          )
        end
      end
    end
  end

  describe "who may run it" do
    test "refused, with nothing rejected: a temporary site admin, an editor, another site's admin, a temporary platform admin, nobody",
         ctx do
      future = DateTime.add(DateTime.utc_now(), 3600)
      other = org("bulk-refused-other")

      temporary_site_admin = user(:viewer)

      member!(temporary_site_admin, ctx.site.id, :editor, %{
        granted_role: :admin,
        granted_role_expires_at: future
      })

      editor = user(:viewer)
      member!(editor, ctx.site.id, :editor)
      other_admin = user(:viewer)
      member!(other_admin, other.id, :admin)
      temporary_platform = user(:viewer, %{granted_role: :admin, granted_role_expires_at: future})

      {_a, row} = applicant(ctx.site.id, days_ago: 10)

      for actor <- [temporary_site_admin, editor, other_admin, temporary_platform, nil],
          mode <- [{:ids, [row.id]}, {:unconfirmed_older_than, 7}] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Registrations.bulk_reject(ctx.site, mode, actor: actor)
      end

      assert status(row) == :pending
      assert rejections(ctx.site.id) == []
    end

    @tag :console_host_declared
    test "allowed: a standing platform admin", ctx do
      {_a, row} = applicant(ctx.site.id)

      assert {:ok, %{rejected: 1}} =
               Registrations.bulk_reject(ctx.site, {:ids, [row.id]}, actor: user(:admin))
    end
  end

  # "This address was rejected here" (#2515): through the inviter's own queue
  # read, so they learn only what the Rejected list shows them.
  describe "rejected_among/3" do
    @tag :console_host_declared
    test "the addresses rejected on this site, case aside; never a waiting or another site's",
         ctx do
      {rejected, row} = applicant(ctx.site.id)
      {:ok, _} = Accounts.reject_registration(row, %{}, actor: ctx.site_admin)
      {waiting, _row} = applicant(ctx.site.id)
      other = org("rejected-among-other")
      {elsewhere, other_row} = applicant(other.id)
      {:ok, _} = Accounts.reject_registration(other_row, %{}, actor: user(:admin))

      emails = [
        String.upcase(to_string(rejected.email)),
        to_string(waiting.email),
        to_string(elsewhere.email),
        "nobody-#{uniq()}@example.com"
      ]

      assert Registrations.rejected_among(ctx.site, emails, actor: ctx.site_admin) ==
               MapSet.new([String.downcase(to_string(rejected.email))])
    end

    test "nothing for an actor who may not read the queue", ctx do
      {rejected, row} = applicant(ctx.site.id)
      {:ok, _} = Accounts.reject_registration(row, %{}, actor: ctx.site_admin)
      editor = user(:viewer)
      member!(editor, ctx.site.id, :editor)

      for actor <- [editor, nil] do
        assert Registrations.rejected_among(ctx.site, [to_string(rejected.email)], actor: actor) ==
                 MapSet.new()
      end

      assert Registrations.rejected_among(ctx.site, [], actor: ctx.site_admin) == MapSet.new()
    end
  end

  # The erasure guard's refusal is forbidden-class but no policy refusal: a
  # run counts it on its row and goes on.
  test "erasure_refused?/1 tells the erasure guard's refusal from a policy one" do
    refused = ErasureRefused.exception([])
    assert Registrations.erasure_refused?(%Ash.Error.Forbidden{errors: [refused]})
    refute Registrations.erasure_refused?(%Ash.Error.Forbidden{errors: []})

    # So does a step of the erasure that failed (#4018).
    failed = ErasureFailed.exception(step: :mail, error: "RuntimeError")
    assert Registrations.erasure_refused?(Ash.Error.to_error_class(failed))
    refute Registrations.erasure_refused?(:other)
  end
end
