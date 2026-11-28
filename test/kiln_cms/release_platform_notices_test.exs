defmodule KilnCMS.ReleasePlatformNoticesTest do
  @moduledoc """
  The pre-rollback drain of platform notices as a release runs it (#3509,
  `bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices()'`): output
  through `IO.puts/1`, `exit({:shutdown, 1})` (what makes `rpc` exit 1) when
  a notice could not be delivered, and a refusal under `eval`. The drain itself is tested
  in `KilnCMS.Security.PlatformNoticeDrainTest`.

  `async: false`: alerts are turned on (`KilnCMS.Test.SecurityAlerts.enable/0`,
  an `Application.put_env`).
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureIO

  alias KilnCMS.Notifications.Notification
  alias KilnCMS.Release
  alias KilnCMS.Repo
  alias KilnCMS.SystemActor
  alias KilnCMS.Test.SecurityAlerts

  @moduletag :capture_log

  setup do
    SecurityAlerts.enable()

    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "release-notices-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    %{id: SecurityAlerts.platform_notice!("all_sessions_revoked_everywhere")}
  end

  test "on the serving node it delivers and prints each notice", %{id: id} do
    output =
      capture_io(fn ->
        assert %{delivered: [^id], failed: []} = Release.run_platform_notice_drain([], true)
      end)

    assert output =~ "Platform notice #{id} (raised "
    assert output =~ "Platform notices: 1 delivered, 0 already delivered, 0 failed"
    assert output =~ "None is waiting: rolling back now loses no platform notice."
    assert [_bell] = Repo.all(Notification)
  end

  test "a notice it could not deliver fails the rpc call, after the report", %{id: id} do
    # The operator's grant taken away for the delivery.
    refuse = fn _notice, deliver -> SystemActor.with_override(:operator, nil, deliver) end

    output =
      capture_io(fn ->
        assert {:shutdown, 1} =
                 catch_exit(Release.run_platform_notice_drain([around_deliver: refuse], true))
      end)

    assert output =~ "Platform notice #{id} (raised "
    assert output =~ "could not be delivered (Ash.Error.Forbidden"
    assert output =~ "1 still waiting: rolling back now loses them."
    assert Repo.all(Notification) == []
  end

  test "a dry run prints what it would deliver and sends nothing", %{id: id} do
    output =
      capture_io(fn ->
        assert %{delivered: [^id], dry_run?: true} =
                 Release.run_platform_notice_drain([dry_run: true], true)
      end)

    assert output =~ "#{id} (raised "
    assert output =~ "would be delivered"
    assert Repo.all(Notification) == []
  end

  test "under eval it refuses, fails the script, and sends nothing", %{id: id} do
    output =
      capture_io(fn ->
        assert {:shutdown, 1} = catch_exit(Release.run_platform_notice_drain([], false))
      end)

    assert output =~ "has not started it"
    assert output =~ "bin/kiln_cms rpc"
    assert Repo.all(Notification) == []
    assert [%{"id" => ^id, "alert_sent_at" => nil}] = SecurityAlerts.dispatches()
  end
end
