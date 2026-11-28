defmodule KilnCMS.Backups.SchedulePingTest do
  @moduledoc """
  A backup schedule's dead-man's-switch ping URL (#2229, part B): which URLs
  a platform admin may save, who may write it and its last ping, and that the
  URL never shows up in an error or the instance security log.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.Test.BackupSchedules

  alias KilnCMS.Backups
  alias KilnCMS.Security
  alias KilnCMS.SystemActor

  @url "https://hc-ping.example.com/0b8e5c4a-secret-token"

  defp changed_events do
    Security.list_instance_events!(actor: platform_admin(), page: [limit: 100])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :backup_schedule_changed))
  end

  defp record(schedule, attrs, actor \\ Backups.system()) do
    Backups.record_backup_schedule_ping(
      schedule,
      Map.merge(%{run_finished_at: DateTime.utc_now()}, attrs),
      actor: actor
    )
  end

  describe "saving a URL" do
    test "a platform admin sets, changes and clears it" do
      admin = platform_admin()
      s = schedule!(%{ping_url: @url}, admin)
      assert s.ping_url == @url

      s = Backups.update_backup_schedule!(s, %{ping_url: @url <> "-2"}, actor: admin)
      assert s.ping_url == @url <> "-2"

      s = Backups.update_backup_schedule!(s, %{ping_url: nil}, actor: admin)
      assert s.ping_url == nil
    end

    test "a blank URL is no URL" do
      assert schedule!(%{ping_url: "   "}).ping_url == nil
    end

    test "private, loopback, link-local, metadata and internal hosts and other schemes are refused, with no value and no URL in the error" do
      admin = platform_admin()
      s = schedule!(%{}, admin)

      for url <- [
            "http://127.0.0.1/x",
            "http://10.0.0.5",
            "http://[::1]/x",
            "http://localhost/x",
            "http://169.254.169.254/latest/meta-data",
            "https://metadata.google.internal/x",
            "http://192.168.1.2/x",
            "file:///etc/passwd",
            "gopher://hc.example.com/x",
            "https://user:pass@hc.example.com/x"
          ] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 Backups.update_backup_schedule(s, %{ping_url: url}, actor: admin),
               "#{url} must be refused"

        assert [%Ash.Error.Changes.InvalidAttribute{field: :ping_url, value: nil}] =
                 Enum.filter(error.errors, &match?(%{field: :ping_url}, &1))

        refute Exception.message(error) =~ url
        refute inspect(error) =~ url

        assert Backups.get_backup_schedule!(s.id, actor: admin).ping_url == nil
      end
    end

    test "a create is checked too" do
      assert {:error, %Ash.Error.Invalid{}} =
               Backups.create_backup_schedule(
                 %{
                   components: [:db],
                   interval: :daily,
                   time_of_day: ~T[03:00:00],
                   starts_on: ~D[2026-01-01],
                   ping_url: "http://10.0.0.5/x"
                 },
                 actor: platform_admin()
               )
    end

    test "an edit that doesn't touch the URL isn't refused by one stored past the check" do
      admin = platform_admin()
      s = schedule!(%{}, admin) |> force!(ping_url: "http://10.0.0.5/x")

      assert %{enabled: false, ping_url: "http://10.0.0.5/x"} =
               Backups.update_backup_schedule!(s, %{enabled: false}, actor: admin)
    end

    test "everyone but a platform admin is refused" do
      s = schedule!()

      for actor <- [user(:editor), user(:viewer), site_admin(), nil, Backups.system()] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Backups.update_backup_schedule(s, %{ping_url: @url}, actor: actor)
      end

      assert Backups.get_backup_schedule!(s.id, actor: Backups.system()).ping_url == nil
    end

    test "the change is audited by name, never by value" do
      admin = platform_admin()
      s = schedule!(%{}, admin)

      Backups.update_backup_schedule!(s, %{ping_url: @url}, actor: admin)

      assert [event] = changed_events()
      assert event.metadata["changed"] == "ping_url"
      refute inspect(event) =~ "hc-ping.example.com"
      refute Jason.encode!(event.metadata) =~ "secret-token"
    end

    test "the URL is redacted from inspect" do
      refute inspect(schedule!(%{ping_url: @url})) =~ "secret-token"
    end
  end

  describe "the last ping" do
    test "only the :backups system actor records it" do
      s = schedule!(%{ping_url: @url})

      for actor <- [
            platform_admin(),
            user(:editor),
            user(:viewer),
            site_admin(),
            nil,
            SystemActor.new(:firing)
          ] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 record(s, %{last_ping_at: DateTime.utc_now(), last_ping_kind: :success}, actor)
      end

      assert {:ok, %{last_ping_kind: :success}} =
               record(s, %{last_ping_at: DateTime.utc_now(), last_ping_kind: :success})
    end

    test "a ping of an older run never records over a newer one's" do
      s = schedule!(%{ping_url: @url})
      newer = ~U[2026-11-28 04:00:00.000000Z]
      older = ~U[2026-11-28 03:00:00.000000Z]

      assert {:ok, s} = record(s, %{last_ping_error: "answered HTTP 404", run_finished_at: newer})

      assert {:error, %Ash.Error.Invalid{} = error} =
               record(s, %{last_ping_error: "timed out", run_finished_at: older})

      assert Enum.any?(error.errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))

      # A retry of the same run's ping still records.
      assert {:ok, %{last_ping_error: nil, last_ping_kind: :fail}} =
               record(s, %{
                 last_ping_at: DateTime.utc_now(),
                 last_ping_kind: :fail,
                 last_ping_error: nil,
                 run_finished_at: newer
               })
    end

    test "nothing is recorded once the URL is cleared" do
      admin = platform_admin()
      s = schedule!(%{ping_url: @url}, admin)
      s = Backups.update_backup_schedule!(s, %{ping_url: nil}, actor: admin)

      assert {:error, %Ash.Error.Invalid{}} =
               record(s, %{last_ping_at: DateTime.utc_now(), last_ping_kind: :success})
    end

    test "changing or clearing the URL clears the last ping; other edits keep it" do
      admin = platform_admin()
      s = schedule!(%{ping_url: @url}, admin)

      {:ok, s} =
        record(s, %{
          last_ping_at: DateTime.utc_now(),
          last_ping_kind: :success,
          last_ping_error: nil
        })

      s = Backups.update_backup_schedule!(s, %{enabled: false}, actor: admin)
      assert s.last_ping_kind == :success

      s = Backups.update_backup_schedule!(s, %{ping_url: @url <> "-2"}, actor: admin)
      assert %{last_ping_at: nil, last_ping_kind: nil, last_ping_error: nil} = s
      assert s.last_ping_run_finished_at != nil

      {:ok, s} = record(s, %{last_ping_error: "timed out"})
      s = Backups.update_backup_schedule!(s, %{ping_url: nil}, actor: admin)
      assert %{last_ping_error: nil} = s
    end
  end
end
