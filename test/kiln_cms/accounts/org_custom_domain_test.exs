defmodule KilnCMS.Accounts.OrgCustomDomainTest do
  @moduledoc """
  `Organization.custom_domain` is stored the way a request names it (#3281).

  Tenant resolution downcases the request host (and drops a trailing dot) and
  matches `custom_domain` exactly, so a domain stored as `WWW.Acme.com` never
  resolved. New writes are normalized; rows stored before that are reported by
  `mix kiln.org_domains`, and normalized by `--fix` where no other org clashes.

  `async: false`: the audit reads the whole organizations table.
  """
  use KilnCMS.DataCase, async: false

  # Creating a second org through the action logs the multi-org advisories
  # (#1661, #1662), and `--fix` logs each change.
  @moduletag :capture_log

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Changes.NormalizeCustomDomain
  alias KilnCMS.Accounts.CustomDomainAudit
  alias KilnCMSWeb.Tenant

  defp n, do: System.unique_integer([:positive])

  defp create(attrs) do
    Accounts.create_organization(
      Map.merge(%{name: "Org", slug: "org-#{n()}"}, attrs),
      authorize?: false
    )
  end

  # Rows stored before the rule: raw SQL, so no action (and no change) runs.
  defp legacy_org!(domain) do
    id = Ecto.UUID.generate()

    KilnCMS.Repo.query!(
      """
      INSERT INTO organizations (id, name, slug, custom_domain, status, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, 'active', now() AT TIME ZONE 'utc', now() AT TIME ZONE 'utc')
      """,
      [Ecto.UUID.dump!(id), "Legacy #{domain}", "legacy-#{n()}", domain]
    )

    Accounts.get_organization!(id, authorize?: false)
  end

  defp stored_domain(id), do: Accounts.get_organization!(id, authorize?: false).custom_domain

  defp resolves?(host, org) do
    case Tenant.fetch_org(host) do
      {:ok, %{id: id}} -> id == org.id
      _other -> false
    end
  end

  test "normalize/1 trims, drops a trailing dot and downcases" do
    assert NormalizeCustomDomain.normalize(" WWW.Acme.COM. ") == "www.acme.com"
    assert NormalizeCustomDomain.normalize("www.acme.com") == "www.acme.com"
    assert NormalizeCustomDomain.normalize(nil) == nil
  end

  describe "the create action" do
    test "stores the domain downcased" do
      i = n()
      assert {:ok, org} = create(%{custom_domain: "WWW.Acme-#{i}.com"})
      assert org.custom_domain == "www.acme-#{i}.com"
      assert stored_domain(org.id) == "www.acme-#{i}.com"
    end

    test "a domain saved with capitals resolves at the host a browser sends" do
      i = n()
      assert {:ok, org} = create(%{custom_domain: "Shop.Mixed-#{i}.COM"})

      assert resolves?("shop.mixed-#{i}.com", org)
      assert resolves?("SHOP.Mixed-#{i}.com.", org)
    end

    test "a domain that differs only in case from a taken one is refused" do
      i = n()
      assert {:ok, _taken} = create(%{custom_domain: "www.taken-#{i}.com"})

      assert {:error, %Ash.Error.Invalid{}} = create(%{custom_domain: "WWW.Taken-#{i}.com"})
    end

    test "no custom domain stays nil" do
      assert {:ok, org} = create(%{})
      assert org.custom_domain == nil
    end
  end

  describe "the update action" do
    test "normalizes a new domain, and it resolves" do
      i = n()
      {:ok, org} = create(%{})

      assert {:ok, updated} =
               Accounts.update_organization(org, %{custom_domain: "News.Update-#{i}.com"},
                 authorize?: false
               )

      assert updated.custom_domain == "news.update-#{i}.com"
      assert resolves?("news.update-#{i}.com", org)
    end

    test "leaves a legacy domain alone when something else changes" do
      org = legacy_org!("Keep.Legacy-#{n()}.com")

      assert {:ok, updated} =
               Accounts.update_organization(org, %{name: "Renamed"}, authorize?: false)

      assert updated.custom_domain == org.custom_domain
    end

    test "clears the domain with nil" do
      {:ok, org} = create(%{custom_domain: "clear-#{n()}.example.com"})

      assert {:ok, updated} =
               Accounts.update_organization(org, %{custom_domain: nil}, authorize?: false)

      assert updated.custom_domain == nil
    end
  end

  describe "CustomDomainAudit" do
    test "sorts legacy domains into fixable and manual" do
      i = n()
      fixable = legacy_org!("Fix.Me-#{i}.com")
      {:ok, _taken} = create(%{custom_domain: "clash-#{i}.com"})
      clash = legacy_org!("Clash-#{i}.COM")
      twin_a = legacy_org!("Twin-#{i}.com")
      twin_b = legacy_org!("TWIN-#{i}.com")

      %{fixable: fixable_list, manual: manual} = CustomDomainAudit.report()
      by_id = Map.new(fixable_list ++ manual, &{&1.org.id, &1})

      assert %{fix: "fix.me-" <> _, collision: []} = by_id[fixable.id]
      assert Enum.any?(fixable_list, &(&1.org.id == fixable.id))

      assert %{fix: nil, collision: ["clash-" <> _]} = by_id[clash.id]
      assert %{fix: nil, collision: [other_a]} = by_id[twin_a.id]
      assert other_a == twin_b.custom_domain
      assert %{fix: nil, collision: [other_b]} = by_id[twin_b.id]
      assert other_b == twin_a.custom_domain

      for org <- [clash, twin_a, twin_b] do
        assert Enum.any?(manual, &(&1.org.id == org.id))
      end
    end

    test "a normalized domain, or none, is not reported" do
      {:ok, with_domain} = create(%{custom_domain: "fine-#{n()}.com"})
      {:ok, without} = create(%{})

      %{fixable: fixable, manual: manual} = CustomDomainAudit.report()
      ids = Enum.map(fixable ++ manual, & &1.org.id)
      refute with_domain.id in ids
      refute without.id in ids
    end

    test "the report alone changes nothing and exits non-zero" do
      org = legacy_org!("Report-#{n()}.Example.com")
      test_pid = self()

      assert {:error, message} =
               CustomDomainAudit.run_and_report([], &send(test_pid, {:line, &1}))

      assert message =~ "not normalized"
      assert_received {:line, "Organizations whose custom domain is not normalized: " <> _}
      assert_received {:line, "  \"Report-" <> _}
      assert stored_domain(org.id) == org.custom_domain
    end

    test "--fix normalizes the fixable rows, logs each, leaves clashes, and they resolve" do
      i = n()
      fixable = legacy_org!("Fix.Me-#{i}.com")
      {:ok, _taken} = create(%{custom_domain: "clash-#{i}.com"})
      clash = legacy_org!("Clash-#{i}.com")

      refute resolves?("fix.me-#{i}.com", fixable)

      log =
        capture_log(fn ->
          assert {:error, _still} = CustomDomainAudit.run_and_report([fix: true], fn _ -> :ok end)
        end)

      assert stored_domain(fixable.id) == "fix.me-#{i}.com"
      assert log =~ "normalized from #{inspect(fixable.custom_domain)} to \"fix.me-#{i}.com\""
      assert resolves?("fix.me-#{i}.com", fixable)

      assert stored_domain(clash.id) == clash.custom_domain
      refute log =~ clash.custom_domain
    end

    test "reports nothing once every domain is normalized" do
      org = legacy_org!("Only-#{n()}.com")
      assert {:ok, fixed} = CustomDomainAudit.fix()
      assert org.id in Enum.map(fixed, & &1.id)

      assert CustomDomainAudit.warning(CustomDomainAudit.report()) == nil
      assert :ok = CustomDomainAudit.run_and_report([], fn _ -> :ok end)
    end

    test "warning/1 names the domains and the task" do
      assert CustomDomainAudit.warning(%{fixable: [], manual: []}) == nil
      org = legacy_org!("Warn-#{n()}.com")

      message = CustomDomainAudit.warning(CustomDomainAudit.report())
      assert message =~ inspect(org.custom_domain)
      assert message =~ "mix kiln.org_domains"
    end
  end

  describe "mix kiln.org_domains" do
    setup do
      previous = Mix.shell()
      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(previous) end)
    end

    test "raises while anything is left, and --fix clears a fixable row" do
      org = legacy_org!("Task-#{n()}.com")

      assert_raise Mix.Error, ~r/not normalized/, fn ->
        Mix.Tasks.Kiln.OrgDomains.run([])
      end

      assert_received {:mix_shell, :info, ["  " <> line]}
      assert line =~ "with --fix"

      assert :ok = Mix.Tasks.Kiln.OrgDomains.run(["--fix"])
      assert stored_domain(org.id) == String.downcase(org.custom_domain)
    end
  end
end
