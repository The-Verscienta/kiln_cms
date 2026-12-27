defmodule KilnCMS.Backups.ConsoleOriginTest do
  @moduledoc """
  The backup writes a browser can ask for are refused server-side while the
  console shares an origin with more than one organization's sites (threat
  model, residual 16): a site's injected head/footer HTML runs same-origin
  with a visiting platform admin's console session, so it could add a
  destination it controls, trust its host key and send it every
  organization's data. Fail-closed: a node that can't tell refuses too.

  The `:backups` system actor (the scheduler, the step chain, a release
  console, `bin/backup`) is never refused: none of them is a browser.

  `async: false`: it writes `:console_host`, `:tenant_org_tracking`, the
  `KilnCMSWeb.Tenant.OrgCount` verdict and `KilnCMS.Backups`' env, all
  VM-global.
  """
  use KilnCMS.DataCase, async: false

  @moduletag :capture_log

  import KilnCMS.Test.BackupDestinations, only: [destination!: 2]

  alias KilnCMS.Accounts
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{CLI, Refused}
  alias KilnCMS.Security
  alias KilnCMS.Test.BackupSchedules
  alias KilnCMSWeb.Tenant
  alias KilnCMSWeb.Tenant.OrgCount

  @stamp "20261118-031700"

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_bco_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "db"))

    backups = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(backups,
        enabled: true,
        dir: dir,
        media_dir: nil,
        rclone_remote: "fake-remote:kiln"
      )
    )

    console = Application.get_env(:kiln_cms, :console_host)
    tracking = Application.get_env(:kiln_cms, :tenant_org_tracking)
    verdict = OrgCount.verdict()
    Application.delete_env(:kiln_cms, :console_host)

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups, backups)
      restore(:console_host, console)
      restore(:tenant_org_tracking, tracking)
      OrgCount.put(verdict)
      File.rm_rf!(dir)
    end)

    admin = BackupSchedules.platform_admin()

    # Stored while one organization exists, so the refusals below are of a
    # write to a destination that is already there.
    %{admin: admin, row: destination!(%{}, admin)}
  end

  defp restore(key, nil), do: Application.delete_env(:kiln_cms, key)
  defp restore(key, value), do: Application.put_env(:kiln_cms, key, value)

  defp second_org! do
    Ash.Seed.seed!(Accounts.Organization, %{
      name: "Second",
      slug: "bco-#{System.unique_integer([:positive])}",
      status: :active
    })
  end

  defp console_host!, do: Application.put_env(:kiln_cms, :console_host, "console.example.test")

  defp stored(row), do: Backups.get_backup_destination!(row.id, actor: Backups.system())

  defp refused?({:error, %Ash.Error.Invalid{errors: errors}}),
    do: Enum.any?(errors, &match?(%Refused{reason: :console_shares_origin}, &1))

  defp refused?(_other), do: false

  @destination_events [
    :backup_destination_created,
    :backup_destination_changed,
    :backup_destination_adoptions_changed,
    :backup_destination_host_key_trusted,
    :backup_destination_tested
  ]

  defp destination_events(admin) do
    Enum.flat_map(@destination_events, fn type ->
      Security.list_instance_events!(%{type: type}, actor: admin)
    end)
  end

  # Every destination write a browser reaches, as `actor`, on `row`.
  defp destination_writes(row, actor) do
    [
      create: fn ->
        Backups.create_backup_destination(
          %{
            name: "Theirs",
            kind: "fake",
            settings: %{"mode" => "ok"},
            secrets: %{"token" => "t"}
          },
          actor: actor
        )
      end,
      update: fn -> Backups.update_backup_destination(row, %{name: "Renamed"}, actor: actor) end,
      adopt: fn ->
        Backups.adopt_backup_directories(row, %{adopt: [Ash.UUID.generate()]}, actor: actor)
      end,
      trust: fn ->
        Backups.trust_backup_destination_host_key(
          row,
          "ssh-ed25519",
          "SHA256:" <> String.duplicate("A", 43),
          :scanned,
          %{previous_fingerprint: nil, scanned_for: %{}},
          actor: actor
        )
      end
    ]
  end

  # SafeUrl's DNS seam, answering a public address and telling this test
  # which name it was asked for.
  defp resolver! do
    test = self()
    safe_url = Application.get_env(:kiln_cms, KilnCMS.Webhooks.SafeUrl, [])

    resolver = fn name ->
      send(test, {:resolved, name})
      {:ok, {:hostent, name, [], :inet, 4, [{93, 184, 216, 34}]}}
    end

    Application.put_env(
      :kiln_cms,
      KilnCMS.Webhooks.SafeUrl,
      Keyword.merge(safe_url, resolve_dns: true, resolver: resolver)
    )

    on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Webhooks.SafeUrl, safe_url) end)
  end

  defp sftp_attrs do
    %{
      name: "NAS",
      kind: "sftp",
      enabled: false,
      settings: %{
        "host" => "nas.example",
        "port" => 22,
        "username" => "kiln",
        "path" => "/backups/kiln"
      },
      secrets: %{"password" => "a-password-123"}
    }
  end

  describe "the rule" do
    test "fails closed: only a console host, or one organization this node counted, allows" do
      assert Tenant.console_origin_refusal(nil, 0, :single) == nil
      assert Tenant.console_origin_refusal(nil, 1, :single) == nil
      assert Tenant.console_origin_refusal(nil, 2, :single) == :console_shares_origin
      assert Tenant.console_origin_refusal(nil, :unknown, :single) == :console_shares_origin
      assert Tenant.console_origin_refusal(nil, 1, :unknown) == :console_shares_origin
      assert Tenant.console_origin_refusal(nil, 1, :multi) == :console_shares_origin

      for count <- [0, 2, :unknown], verdict <- [:single, :multi, :unknown] do
        assert Tenant.console_origin_refusal("console.example.test", count, verdict) == nil
      end
    end

    # #3473: the reason only words the refusal; it refuses exactly when the
    # rule does, and names a known count apart from one that can't be told.
    test "its reason refuses exactly when it does, and tells several organizations from unknown" do
      for host <- [nil, "console.example.test"],
          count <- [0, 1, 2, :unknown],
          verdict <- [:single, :multi, :unknown] do
        refused? = Tenant.console_origin_refusal(host, count, verdict) != nil
        assert Tenant.console_origin_refusal_reason(host, count, verdict) != nil == refused?
      end

      assert Tenant.console_origin_refusal_reason(nil, 2, :single) == :several_orgs
      assert Tenant.console_origin_refusal_reason(nil, 1, :multi) == :several_orgs
      assert Tenant.console_origin_refusal_reason(nil, :unknown, :multi) == :several_orgs
      assert Tenant.console_origin_refusal_reason(nil, :unknown, :single) == :org_count_unknown
      assert Tenant.console_origin_refusal_reason(nil, 1, :unknown) == :org_count_unknown
    end

    test "the download's reason follows the organizations and the node's verdict" do
      assert Backups.download_refusal_reason() == nil
      second_org!()
      assert Backups.download_refusal_reason() == :several_orgs

      Application.put_env(:kiln_cms, :tenant_org_tracking, true)
      OrgCount.put(:unknown)
      assert Backups.download_refusal_reason() == :org_count_unknown
      assert Backups.download_refusal() == :console_shares_origin
    end

    test "the download's rule is this one", %{admin: admin} do
      assert Backups.download_refusal() == nil
      second_org!()
      assert Backups.download_refusal() == :console_shares_origin
      assert Backups.console_origin_refusal(admin) == :console_shares_origin
    end

    test "the backups system actor is never refused" do
      second_org!()
      assert Backups.console_origin_refusal(Backups.system()) == nil
    end

    test "another subsystem's system actor is" do
      second_org!()

      assert Backups.console_origin_refusal(KilnCMS.SystemActor.new(:firing)) ==
               :console_shares_origin
    end

    test "where the node keeps a verdict, only :single allows", %{admin: admin} do
      Application.put_env(:kiln_cms, :tenant_org_tracking, true)

      for verdict <- [:unknown, :multi] do
        OrgCount.put(verdict)
        assert Backups.console_origin_refusal(admin) == :console_shares_origin
      end

      OrgCount.put(:single)
      assert Backups.console_origin_refusal(admin) == nil
    end
  end

  describe "destinations, with two organizations and no console host" do
    setup do
      second_org!()
      :ok
    end

    test "every write is refused as a platform admin, and nothing is written", %{
      admin: admin,
      row: row
    } do
      before = stored(row)
      events = destination_events(admin)

      for {name, write} <- destination_writes(row, admin) do
        assert refused?(write.()), "#{name} was not refused"
      end

      assert stored(row) == before
      assert [_only] = Backups.list_backup_destinations!(actor: admin)
      assert destination_events(admin) == events
    end

    test "Test, the env Test and Check host key are refused before any I/O", %{
      admin: admin,
      row: row
    } do
      events = destination_events(admin)

      assert {:error, :console_shares_origin} = Backups.test_destination(row.id, actor: admin)
      assert {:error, :console_shares_origin} = Backups.test_env_destination(actor: admin)

      assert {:error, :console_shares_origin} =
               Backups.scan_destination_host_key(row.id, actor: admin)

      assert stored(row).last_tested_at == nil
      assert destination_events(admin) == events
    end

    test "a refused create checks nothing else: no DNS lookup, and only the refusal", %{
      admin: admin
    } do
      resolver!()

      assert {:error, %Ash.Error.Invalid{errors: [%Refused{reason: :console_shares_origin}]}} =
               Backups.create_backup_destination(sftp_attrs(), actor: admin)

      refute_received {:resolved, _name}
    end

    # #2222: a WebDAV create is a destination write like any other.
    test "a WebDAV create is refused too", %{admin: admin} do
      attrs = %{
        name: "Cloud",
        kind: "webdav",
        enabled: false,
        settings: %{"url" => "https://cloud.example/dav/kiln", "username" => "kiln"},
        secrets: %{"password" => "a-password-123"}
      }

      resolver!()

      assert {:error, %Ash.Error.Invalid{errors: [%Refused{reason: :console_shares_origin}]}} =
               Backups.create_backup_destination(attrs, actor: admin)

      refute_received {:resolved, _name}
      assert [_only] = Backups.list_backup_destinations!(actor: admin)
    end

    test "a non-admin is told forbidden, not the origin", %{row: row} do
      editor = BackupSchedules.user(:editor)

      assert {:error, %Ash.Error.Forbidden{}} = Backups.test_destination(row.id, actor: editor)
      assert {:error, %Ash.Error.Forbidden{}} = Backups.test_env_destination(actor: editor)

      assert {:error, %Ash.Error.Forbidden{}} =
               Backups.scan_destination_host_key(row.id, actor: editor)
    end

    test "deleting and reordering a destination still work", %{admin: admin, row: row} do
      assert {:ok, _} = Backups.reorder_backup_destination(row, %{position: 3}, actor: admin)
      assert :ok = Backups.destroy_backup_destination(stored(row), actor: admin)
    end
  end

  describe "a rescan (#3838), with two organizations and no console host" do
    test "a platform admin is refused, and nothing is asked or recorded" do
      second_org!()
      admin = BackupSchedules.platform_admin()

      assert Backups.rescan(admin) == {:error, :console_shares_origin}

      refute Enum.any?(
               Security.list_instance_events!(actor: admin),
               &(&1.type == :backup_rescanned)
             )
    end

    test "the command line is not" do
      second_org!()
      assert {:ok, %{scope: :local}} = Backups.rescan(Backups.system(), destinations: false)
    end
  end

  describe "destinations, allowed" do
    test "with a console host of its own, each works", %{admin: admin, row: row} do
      second_org!()
      console_host!()

      for {name, write} <- destination_writes(row, admin) do
        refute refused?(write.()), "#{name} was refused"
      end

      assert {:ok, %{last_test_ok: true}} = Backups.test_destination(row.id, actor: admin)
      assert {:error, reason} = Backups.scan_destination_host_key(row.id, actor: admin)
      refute reason == :console_shares_origin
    end

    # The seam the refused create above is checked against: an allowed one
    # does look the host up.
    test "with one organization, a create looks the SFTP host up", %{admin: admin} do
      resolver!()
      assert {:ok, _row} = Backups.create_backup_destination(sftp_attrs(), actor: admin)
      assert_received {:resolved, ~c"nas.example"}
    end

    test "with one organization and no console host, each works", %{admin: admin, row: row} do
      for {name, write} <- destination_writes(row, admin) do
        refute refused?(write.()), "#{name} was refused"
      end

      assert {:ok, %{last_test_ok: true}} = Backups.test_destination(row.id, actor: admin)
    end
  end

  describe "asking for a backup, with two organizations and no console host" do
    @describetag :pg_tools

    setup do
      second_org!()
      :ok
    end

    test "Back up now, Resume and Re-send are refused as a platform admin, and nothing starts",
         %{admin: admin} do
      assert {:error, :console_shares_origin} = Backups.request([trigger: "manual"], admin)

      assert {:error, :console_shares_origin} =
               Backups.request([trigger: "manual", resume: @stamp], admin)

      assert {:error, :console_shares_origin} = Backups.resend_offsite(@stamp, admin)

      assert Backups.in_flight() == nil
      assert KilnCMS.Test.BackupChain.step_jobs() == []
    end

    test "the system actor still starts one, and a re-send is not refused for the origin" do
      assert {:ok, %{status: :started}} =
               Backups.request([trigger: "console"], Backups.system())

      assert {:error, reason} = Backups.resend_offsite(@stamp, Backups.system())
      refute reason == :console_shares_origin
    end

    test "a scheduled backup still starts" do
      # The schedule's create is a platform admin's write, refused here too
      # (ADR 0093); the seam lets the fixture make one, then goes away so the
      # start below runs under the refusal.
      KilnCMS.ConsoleOriginHelpers.declare_console_host()

      schedule =
        BackupSchedules.schedule!()
        |> BackupSchedules.force!(baseline_at: ~U[2026-01-01 00:00:00.000000Z])

      KilnCMS.ConsoleOriginHelpers.forget_console_host()

      assert {:ok, %{status: :started}} =
               Backups.request_scheduled([schedule.id], DateTime.utc_now(), Backups.system())
    end

    test "bin/backup run still starts one" do
      assert {0, output} = CLI.main(["run"], [])
      assert IO.iodata_to_binary(output) =~ "Backup started"
      assert %{trigger: "console"} = Backups.in_flight()
    end
  end

  describe "asking for a backup, allowed" do
    @describetag :pg_tools

    test "with a console host of its own, Back up now starts one", %{admin: admin} do
      second_org!()
      console_host!()
      assert {:ok, %{status: :started}} = Backups.request([trigger: "manual"], admin)
    end

    test "with one organization, Back up now starts one", %{admin: admin} do
      assert {:ok, %{status: :started}} = Backups.request([trigger: "manual"], admin)
    end

    test "with a console host, a re-send is not refused for the origin", %{admin: admin} do
      second_org!()
      console_host!()
      assert {:error, reason} = Backups.resend_offsite(@stamp, admin)
      refute reason == :console_shares_origin
    end
  end
end
