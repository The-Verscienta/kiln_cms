defmodule KilnCMS.Backups.Destination.SftpHostKeyAlertTest do
  @moduledoc """
  The `backup_host_key_changed` alert's window is the destination's own
  (#3201): two servers whose keys change inside one alert window each raise
  an alert naming them, while one server failing again inside the hour
  raises neither a second event nor a second alert. The rows stay platform
  alerts. `refused/2` stamps the refusal on the row every time (#3427).

  `async: false`: it turns security alerts on, sets the alert window length
  and `BACKUP_SFTP_PRIVATE_HOSTS` (all application env, VM-global).
  """
  use KilnCMS.DataCase, async: false

  @moduletag :capture_log

  import ExUnit.CaptureLog

  alias KilnCMS.Backups
  alias KilnCMS.Backups.Destination.Sftp
  alias KilnCMS.Backups.Destination.Sftp.{HostKeyAlert, PendingRefusals}
  alias KilnCMS.Notifications
  alias KilnCMS.Notifications.Notification
  alias KilnCMS.Security
  alias KilnCMS.Security.{AlertDispatch, Alerts, AlertText}
  alias KilnCMS.Security.Changes.DeliverAlert
  alias KilnCMS.Test.{BackupSchedules, SecurityAlerts}

  @offered "SHA256:" <> String.duplicate("O", 43)
  @trusted "SHA256:" <> String.duplicate("T", 43)

  setup do
    SecurityAlerts.enable()
    # The table is the VM's.
    PendingRefusals.clear()
    on_exit(&PendingRefusals.clear/0)
    # One long window, opened under a second ago: both mismatches fall in it.
    Application.put_env(:kiln_cms, :security_alert_window_ms, window())

    previous = Application.get_env(:kiln_cms, Sftp, [])
    Application.put_env(:kiln_cms, Sftp, Keyword.put(previous, :private_hosts, ["127.0.0.1"]))

    on_exit(fn ->
      Application.delete_env(:kiln_cms, :security_alert_window_ms)
      Application.put_env(:kiln_cms, Sftp, previous)
    end)

    %{platform: BackupSchedules.platform_admin()}
  end

  defp window, do: KilnCMS.Test.BudgetWindow.fresh_window_ms()

  defp destination!(actor) do
    Backups.create_backup_destination!(
      %{
        name: "NAS #{System.unique_integer([:positive])}",
        kind: "sftp",
        enabled: false,
        settings: %{
          "host" => "127.0.0.1",
          "port" => 2222,
          "username" => "kiln",
          "path" => "/backups/#{System.unique_integer([:positive])}"
        },
        secrets: %{"password" => "not-a-real-password"}
      },
      actor: actor
    )
  end

  defp mismatch!(row), do: :ok = HostKeyAlert.mismatch(row.id, "sftp", @offered, @trusted)

  defp alert_rows,
    do: Enum.filter(SecurityAlerts.dispatches(), &(&1["kind"] == "backup_host_key_changed"))

  defp events do
    Security.list_instance_events!(actor: BackupSchedules.platform_admin(), page: [limit: 100])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :backup_destination_host_key_mismatch))
  end

  defp bells do
    Notification
    |> KilnCMS.Repo.all()
    |> Enum.filter(&(&1.event == :security_alert))
  end

  defp dispatch(raw) do
    %AlertDispatch{
      id: raw["id"],
      scope: raw["scope"],
      kind: raw["kind"],
      channel: :platform,
      org_id: raw["org_id"],
      window_index: raw["window_index"],
      window_started_at: utc(raw["window_started_at"]),
      window_ends_at: utc(raw["window_ends_at"]),
      notice: raw["notice"],
      inserted_at: utc(raw["inserted_at"])
    }
  end

  defp utc(%DateTime{} = at), do: at
  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  test "two destinations in one window each raise an alert naming them", ctx do
    first = destination!(ctx.platform)
    second = destination!(ctx.platform)

    mismatch!(first)
    mismatch!(second)

    rows = alert_rows()
    assert length(rows) == 2

    # Both in the same alert window, each in its destination's own scope.
    assert rows |> Enum.map(& &1["window_index"]) |> Enum.uniq() |> length() == 1

    assert rows |> Enum.map(& &1["scope"]) |> Enum.sort() ==
             Enum.sort([HostKeyAlert.scope(first.id), HostKeyAlert.scope(second.id)])

    assert rows |> Enum.map(& &1["notice"]["destination"]) |> Enum.sort() ==
             Enum.sort([first.name, second.name])

    # Still platform alerts.
    assert Enum.all?(rows, &(&1["channel"] == "platform"))

    for raw <- rows do
      %{data: data, bell: bell} = DeliverAlert.build_plan(dispatch(raw), :alert)
      assert data.destination == raw["notice"]["destination"]
      assert Enum.map(bell, & &1.id) == [ctx.platform.id]

      assert AlertText.headline(AlertText.details(data)) ==
               "A backup server's host key changed: #{raw["notice"]["destination"]}"
    end

    SecurityAlerts.deliver()

    assert Enum.all?(alert_rows(), &match?(%{"alert_sent_at" => %{}}, &1))

    bells = bells()
    assert length(bells) == 2
    assert Enum.all?(bells, &(&1.content_type == Notifications.platform_alert_content_type()))
    assert Enum.all?(bells, &(&1.user_id == ctx.platform.id))
  end

  test "the same destination twice within the hour is one event and one alert", ctx do
    row = destination!(ctx.platform)

    mismatch!(row)
    mismatch!(row)

    assert [event] = events()
    assert event.target_id == row.id

    assert [%{"scope" => scope}] = alert_rows()
    assert scope == HostKeyAlert.scope(row.id)
  end

  test "a platform admin can't turn it off: turning off the optional kinds still sends it",
       ctx do
    refute :backup_host_key_changed in Alerts.platform_optional_kinds()

    Security.save_platform_alert_settings!(
      %{disabled_kinds: Enum.map(Alerts.platform_optional_kinds(), &Atom.to_string/1)},
      actor: ctx.platform
    )

    row = destination!(ctx.platform)
    mismatch!(row)
    SecurityAlerts.deliver()

    assert [%{"alert_sent_at" => %{}}] = alert_rows()
    assert [_bell] = bells()
  end

  test "with alerts off, the event is still recorded and no window is claimed", ctx do
    Application.put_env(:kiln_cms, KilnCMS.Security.Alerts, enabled: false)

    row = destination!(ctx.platform)
    mismatch!(row)

    assert [_event] = events()
    assert alert_rows() == []
  end

  describe "refused/2 (#3427)" do
    defp trusting!(row, fingerprint, actor) do
      {:ok, row} =
        Backups.trust_backup_destination_host_key(
          row,
          "ssh-ed25519",
          fingerprint,
          :entered,
          %{previous_fingerprint: nil, scanned_for: Sftp.Target.server(row.settings)},
          actor: actor
        )

      row
    end

    defp refused_at(row),
      do: Backups.get_backup_destination!(row.id, actor: Backups.system()).host_key_refused_at

    test "stamps every refusal, even when the hour's alert is already claimed", ctx do
      row = ctx.platform |> destination!() |> trusting!(@trusted, ctx.platform)
      assert refused_at(row) == nil

      mismatch!(row)
      assert :ok = HostKeyAlert.refused(row.id, @trusted)
      first = refused_at(row)
      assert %DateTime{} = first

      # The hourly claim is taken: no second event, but a second stamp.
      mismatch!(row)
      assert :ok = HostKeyAlert.refused(row.id, @trusted)
      assert DateTime.compare(refused_at(row), first) == :gt
      assert [_one_event] = events()
    end

    test "a refusal of a key the row no longer trusts changes nothing", ctx do
      row = ctx.platform |> destination!() |> trusting!(@trusted, ctx.platform)
      before = Backups.get_backup_destination!(row.id, actor: Backups.system())

      log = capture_log(fn -> assert :ok = HostKeyAlert.refused(row.id, @offered) end)

      refute log =~ "not stamped"
      after_ = Backups.get_backup_destination!(row.id, actor: Backups.system())
      assert after_.host_key_refused_at == nil
      assert after_.updated_at == before.updated_at
    end

    test "a row with no trusted key, a gone row and no id stamp nothing", ctx do
      row = destination!(ctx.platform)
      assert :ok = HostKeyAlert.refused(row.id, @trusted)
      assert refused_at(row) == nil

      assert :ok = HostKeyAlert.refused(Ash.UUID.generate(), @trusted)
      assert :ok = HostKeyAlert.refused(nil, @trusted)
    end

    test "a failed write is logged, never raised" do
      log = capture_log(fn -> assert :ok = HostKeyAlert.refused("not-a-uuid", @trusted) end)
      assert log =~ "an SFTP host key refusal was not stamped"

      # No row can have that id: kept, it would stop retention for good.
      assert PendingRefusals.all() == []
    end
  end

  # A refusal whose write failed, or was cut off (#3767). The write is made to
  # fail by taking the `:backups` system actor's grant away.
  describe "a refusal that couldn't be stamped" do
    defp unstamped!(row, fingerprint \\ @trusted) do
      log =
        capture_log(fn ->
          assert :ok =
                   Backups.with_actor(nil, fn -> HostKeyAlert.refused(row.id, fingerprint) end)
        end)

      assert log =~ "an SFTP host key refusal was not stamped"
      assert [{id, ^fingerprint, at}] = PendingRefusals.all()
      assert id == row.id
      at
    end

    test "is kept, and stamped later with the time it was met", ctx do
      row = ctx.platform |> destination!() |> trusting!(@trusted, ctx.platform)
      at = unstamped!(row)
      assert refused_at(row) == nil

      assert :ok = HostKeyAlert.flush_refusals()
      assert refused_at(row) == at
      assert PendingRefusals.all() == []
    end

    test "stays kept while it still can't be written", ctx do
      row = ctx.platform |> destination!() |> trusting!(@trusted, ctx.platform)
      at = unstamped!(row)

      assert {:error, _kind} = Backups.with_actor(nil, &HostKeyAlert.flush_refusals/0)
      assert [{_id, @trusted, ^at}] = PendingRefusals.all()
    end

    test "one that was stamped leaves nothing behind", ctx do
      row = ctx.platform |> destination!() |> trusting!(@trusted, ctx.platform)
      assert :ok = HostKeyAlert.refused(row.id, @trusted)
      assert PendingRefusals.all() == []
    end

    test "never moves a later stamp back", ctx do
      row = ctx.platform |> destination!() |> trusting!(@trusted, ctx.platform)
      at = unstamped!(row)
      # Met on another node since, which could write it.
      later = DateTime.add(at, 60)

      assert {:ok, _row} =
               Backups.record_backup_destination_host_key_refused(
                 row,
                 @trusted,
                 %{refused_at: later},
                 actor: Backups.system()
               )

      assert :ok = HostKeyAlert.flush_refusals()
      assert refused_at(row) == later
      assert PendingRefusals.all() == []
    end

    test "is dropped once the row trusts another key, or is gone", ctx do
      row = ctx.platform |> destination!() |> trusting!(@offered, ctx.platform)
      unstamped!(row, @trusted)
      assert :ok = HostKeyAlert.flush_refusals()
      assert refused_at(row) == nil
      assert PendingRefusals.all() == []

      gone = destination!(ctx.platform)
      unstamped!(gone)
      :ok = Backups.destroy_backup_destination(gone, actor: ctx.platform)
      assert :ok = HostKeyAlert.flush_refusals()
      assert PendingRefusals.all() == []
    end

    test "counts on the rows before it is stamped, for the key it was met with", ctx do
      row = ctx.platform |> destination!() |> trusting!(@trusted, ctx.platform)
      other = ctx.platform |> destination!() |> trusting!(@trusted, ctx.platform)
      at = unstamped!(row)

      assert [%{host_key_refused_at: ^at}, ^other] = HostKeyAlert.with_pending([row, other])

      later = %{row | host_key_refused_at: DateTime.add(at, 60)}
      assert HostKeyAlert.with_pending([later]) == [later]

      earlier = %{row | host_key_refused_at: DateTime.add(at, -60)}
      assert [%{host_key_refused_at: ^at}] = HostKeyAlert.with_pending([earlier])

      retrusted = put_in(row.host_key["fingerprint"], @offered)
      assert HostKeyAlert.with_pending([retrusted]) == [retrusted]

      # Rows of other kinds, or trusting nothing, pass through.
      assert HostKeyAlert.with_pending([%{id: row.id, kind: "local"}]) ==
               [%{id: row.id, kind: "local"}]
    end

    test "only the latest of one key is kept, and a later one outlives a drop" do
      id = Ash.UUID.generate()
      first = DateTime.utc_now()
      second = DateTime.add(first, 5)

      :ok = PendingRefusals.keep(id, @trusted, first)
      :ok = PendingRefusals.keep(id, @trusted, second)
      # An older one arriving late takes nothing from the newer.
      assert {id, @trusted, second} in PendingRefusals.all()

      :ok = PendingRefusals.keep(id, @offered, first)
      :ok = PendingRefusals.drop(id, @trusted, first)
      assert PendingRefusals.all() == [{id, @offered, first}, {id, @trusted, second}]

      :ok = PendingRefusals.drop(id, @trusted, second)
      assert PendingRefusals.all() == [{id, @offered, first}]
    end
  end
end
