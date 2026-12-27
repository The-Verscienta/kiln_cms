defmodule KilnCMS.Accounts.RegistrationExpiryTest do
  @moduledoc """
  Expiry of unconfirmed registrations (#2515): the site's
  `SiteRegistration.expire_unconfirmed_after_days`, who may set it,
  `OrgMembership.:expire_registration` (system-only, never erases, mails
  nobody), `Registrations.expire_unconfirmed/2` and
  `Registrations.ExpiryWorker`. The console is
  `KilnCMSWeb.RegistrationApprovalTest`; turning the job off is
  `KilnCMSWeb.RegistrationExpiryJobOffTest`.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import Swoosh.TestAssertions

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.RegistrationRefused
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.RegistrationPolicy
  alias KilnCMS.Accounts.Registrations
  alias KilnCMS.Accounts.Registrations.ExpiryWorker
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Security
  alias KilnCMS.SystemActor

  @moduletag :capture_log

  defp uniq, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "expiry-#{uniq()}@example.com",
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
  defp applicant(org_id, opts) do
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

  defp expire_after!(org_id, days, attrs \\ %{}) do
    CMS.save_site_registration!(
      Map.merge(%{approval_required: true, expire_unconfirmed_after_days: days}, attrs),
      actor: user(:admin),
      tenant: org_id
    )
  end

  defp temporary_site_admin(org_id) do
    temporary = user(:viewer)

    member!(temporary, org_id, :editor, %{
      granted_role: :admin,
      granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
    })

    temporary
  end

  defp temporary_platform_admin,
    do: user(:viewer, %{granted_role: :admin, granted_role_expires_at: future()})

  defp future, do: DateTime.add(DateTime.utc_now(), 3600)

  setup do
    %{site: org("expiry")}
  end

  describe "the setting" do
    test "1..365 days, or nil for never; 0 and 366 are refused", ctx do
      admin = user(:admin)

      for days <- [0, 366, -1] do
        assert {:error, %Ash.Error.Invalid{}} =
                 CMS.save_site_registration(%{expire_unconfirmed_after_days: days},
                   actor: admin,
                   tenant: ctx.site.id
                 )
      end

      for days <- [1, 365, nil] do
        assert {:ok, %{expire_unconfirmed_after_days: ^days}} =
                 CMS.save_site_registration(%{expire_unconfirmed_after_days: days},
                   actor: admin,
                   tenant: ctx.site.id
                 )
      end
    end

    test "its upper bound is the bulk rejection's" do
      constraints =
        KilnCMS.CMS.SiteRegistration
        |> Ash.Resource.Info.attribute(:expire_unconfirmed_after_days)
        |> Map.fetch!(:constraints)

      assert constraints[:max] == Registrations.bulk_max_days()
      assert constraints[:min] == 1
    end

    test "settings/1 reads it; off with no row", ctx do
      assert {:ok, %{expire_unconfirmed_after_days: nil}} = RegistrationPolicy.settings(ctx.site)
      expire_after!(ctx.site.id, 14)
      assert {:ok, %{expire_unconfirmed_after_days: 14}} = RegistrationPolicy.settings(ctx.site)
    end
  end

  describe "who may change the setting" do
    test "a standing site admin may", ctx do
      admin = user(:viewer)
      member!(admin, ctx.site.id, :admin)

      assert {:ok, %{expire_unconfirmed_after_days: 30}} =
               CMS.save_site_registration(%{expire_unconfirmed_after_days: 30},
                 actor: admin,
                 tenant: ctx.site.id
               )
    end

    test "a temporary site admin and a temporary platform admin may not, on save, update or destroy",
         ctx do
      row = expire_after!(ctx.site.id, 30)

      for actor <- [temporary_site_admin(ctx.site.id), temporary_platform_admin()] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 CMS.save_site_registration(%{expire_unconfirmed_after_days: 7},
                   actor: actor,
                   tenant: ctx.site.id
                 )

        assert Exception.message(error) =~ "standing admin"

        # Turning it off is a change too.
        assert {:error, %Ash.Error.Invalid{}} =
                 CMS.save_site_registration(%{expire_unconfirmed_after_days: nil},
                   actor: actor,
                   tenant: ctx.site.id
                 )

        assert {:error, %Ash.Error.Invalid{}} =
                 CMS.update_site_registration(row, %{expire_unconfirmed_after_days: 2},
                   actor: actor,
                   tenant: ctx.site.id
                 )

        assert {:error, %Ash.Error.Invalid{}} =
                 CMS.reset_site_registration(row, actor: actor, tenant: ctx.site.id)
      end

      assert {:ok, %{expire_unconfirmed_after_days: 30}} = RegistrationPolicy.settings(ctx.site)
    end

    test "a temporary admin may still save the other switches with the value unchanged", ctx do
      expire_after!(ctx.site.id, 30)

      for actor <- [temporary_site_admin(ctx.site.id), temporary_platform_admin()] do
        assert {:ok, %{approval_required: false, expire_unconfirmed_after_days: 30}} =
                 CMS.save_site_registration(
                   %{approval_required: false, expire_unconfirmed_after_days: 30},
                   actor: actor,
                   tenant: ctx.site.id
                 )
      end
    end

    test "a temporary admin may not turn it on for a site with no row", ctx do
      assert {:error, %Ash.Error.Invalid{}} =
               CMS.save_site_registration(%{expire_unconfirmed_after_days: 7},
                 actor: temporary_site_admin(ctx.site.id),
                 tenant: ctx.site.id
               )
    end

    test "an editor gets the policy's refusal, not the grant rules", ctx do
      editor = user(:viewer)
      member!(editor, ctx.site.id, :editor)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.save_site_registration(%{expire_unconfirmed_after_days: 7},
                 actor: editor,
                 tenant: ctx.site.id
               )
    end
  end

  describe "OrgMembership.:expire_registration" do
    test "rejects an unconfirmed row, keeps the account, mails nobody, records expired",
         ctx do
      {applicant, row} = applicant(ctx.site.id, days_ago: 10)

      assert {:ok, %{status: :rejected, decided_at: %DateTime{} = decided_at}} =
               Accounts.expire_registration(row, actor: Registrations.system())

      # What tells it from an admin's rejection, so a confirmation may undo it.
      assert reload(row).expired_at == decided_at

      assert %{anonymized_at: nil} = Accounts.get_user!(applicant.id, authorize?: false)
      assert_no_email_sent()

      assert [%{metadata: metadata, target_id: target_id}] = rejections(ctx.site.id)
      assert metadata == %{"outcome" => "kept", "expired" => true}
      assert target_id == applicant.id
    end

    test "an applicant who confirmed since the read is left waiting", ctx do
      {applicant, row} = applicant(ctx.site.id, days_ago: 10)
      Ash.Seed.update!(applicant, %{confirmed_at: DateTime.utc_now()})

      assert {:error, error} = Accounts.expire_registration(row, actor: Registrations.system())
      assert RegistrationRefused.reason(error) == :confirmed
      assert status(row) == :pending
      assert rejections(ctx.site.id) == []
    end

    test "a row no longer waiting is refused", ctx do
      {_applicant, row} = applicant(ctx.site.id, days_ago: 10)
      {:ok, _} = Accounts.expire_registration(row, actor: Registrations.system())

      assert {:error, error} = Accounts.expire_registration(row, actor: Registrations.system())
      assert RegistrationRefused.reason(error) == :not_pending
    end

    @tag :console_host_declared
    test "refused to every person, the platform admin included, and to other system code",
         ctx do
      {_applicant, row} = applicant(ctx.site.id, days_ago: 10)
      site_admin = user(:viewer)
      member!(site_admin, ctx.site.id, :admin)

      for actor <- [
            site_admin,
            user(:admin),
            temporary_platform_admin(),
            nil,
            SystemActor.new(:registrations),
            SystemActor.new(:invitations)
          ] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.expire_registration(row, actor: actor)
      end

      assert status(row) == :pending
      assert rejections(ctx.site.id) == []
    end
  end

  describe "expire_unconfirmed/2" do
    test "only unconfirmed rows older than N days; confirmed and newer rows untouched", ctx do
      {_a, old_unconfirmed} = applicant(ctx.site.id, days_ago: 10)
      {_b, old_confirmed} = applicant(ctx.site.id, days_ago: 10, confirmed?: true)
      {_c, new_unconfirmed} = applicant(ctx.site.id, days_ago: 1)

      assert {:ok, %{rejected: 1, kept: 1, erased: 0, skipped: 0, more?: false}} =
               Registrations.expire_unconfirmed(ctx.site, 7)

      assert status(old_unconfirmed) == :rejected
      assert status(old_confirmed) == :pending
      assert status(new_unconfirmed) == :pending
    end

    test "an erasing site still keeps the expired account", ctx do
      expire_after!(ctx.site.id, 7, %{rejected_accounts: :erase_unconfirmed})
      {applicant, row} = applicant(ctx.site.id, days_ago: 10)

      assert {:ok, %{rejected: 1, erased: 0, kept: 1}} =
               Registrations.expire_unconfirmed(ctx.site, 7)

      assert status(row) == :rejected
      assert %{anonymized_at: nil} = Accounts.get_user!(applicant.id, authorize?: false)
      assert [%{metadata: %{"outcome" => "kept", "expired" => true}}] = rejections(ctx.site.id)
    end

    test "loops past bulk_cap within one run", ctx do
      rows =
        for n <- 1..(Registrations.bulk_cap() + 2) do
          {_a, row} = applicant(ctx.site.id, days_ago: 400 - n)
          row
        end

      assert {:ok, %{rejected: rejected, more?: false}} =
               Registrations.expire_unconfirmed(ctx.site, 7)

      assert rejected == Registrations.bulk_cap() + 2
      assert Enum.all?(rows, &(status(&1) == :rejected))
      assert Registrations.expiry_cap() > Registrations.bulk_cap()
    end

    test "without the grant, the run is refused and nothing is touched", ctx do
      {_a, row} = applicant(ctx.site.id, days_ago: 10)

      assert {:error, %Ash.Error.Forbidden{}} =
               SystemActor.with_override(
                 :registration_expiry,
                 SystemActor.new(:registrations),
                 fn -> Registrations.expire_unconfirmed(ctx.site, 7) end
               )

      assert status(row) == :pending
    end
  end

  describe "ExpiryWorker" do
    test "expires the sites that have it on, and only those", ctx do
      other = org("expiry-off")
      expire_after!(ctx.site.id, 7)
      {_a, expiring} = applicant(ctx.site.id, days_ago: 10)
      {_b, confirmed} = applicant(ctx.site.id, days_ago: 10, confirmed?: true)
      {_c, untouched} = applicant(other.id, days_ago: 100)

      assert %{rejected: 1, failed: 0} = ExpiryWorker.run()
      assert :ok = ExpiryWorker.perform(%Oban.Job{})

      assert status(expiring) == :rejected
      assert status(confirmed) == :pending
      assert status(untouched) == :pending
      assert rejections(other.id) == []
    end

    test "a site whose setting cannot be read is skipped", ctx do
      expire_after!(ctx.site.id, 7)
      {_a, row} = applicant(ctx.site.id, days_ago: 10)

      assert %{rejected: 0, skipped_sites: skipped} =
               KilnCMS.OrgSettings.with_actor(:registrations, nil, fn -> ExpiryWorker.run() end)

      assert skipped >= 1
      assert status(row) == :pending
    end

    test "is scheduled by default" do
      assert ExpiryWorker.enabled?()
    end
  end
end
