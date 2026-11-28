defmodule Mix.Tasks.Kiln.Security.DrainPlatformNoticesTest do
  @moduledoc """
  `mix kiln.security.drain_platform_notices` (#3509): what it prints, the
  `--dry-run` flag, and a non-zero exit when a notice could not be
  delivered. The drain itself is tested in
  `KilnCMS.Security.PlatformNoticeDrainTest`.

  `async: false`: alerts are turned on (`KilnCMS.Test.SecurityAlerts.enable/0`,
  an `Application.put_env`), and the task prints through the process-global
  Mix shell.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureIO

  alias KilnCMS.Notifications.Notification
  alias KilnCMS.Repo
  alias KilnCMS.Test.SecurityAlerts
  alias Mix.Tasks.Kiln.Security.DrainPlatformNotices

  @moduletag :capture_log

  setup do
    SecurityAlerts.enable()

    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "drain-task-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    %{id: SecurityAlerts.platform_notice!()}
  end

  # The task calls `exit({:shutdown, 1})` when a notice could not be
  # delivered: a same-process exit, caught here.
  defp run_task(argv) do
    output =
      capture_io(fn ->
        result =
          try do
            DrainPlatformNotices.run(argv)
            :ok
          catch
            :exit, reason -> {:exit, reason}
          end

        send(self(), {:task_result, result})
      end)

    assert_received {:task_result, result}
    {result, output}
  end

  test "delivers and prints each notice, and exits normally", %{id: id} do
    assert {:ok, output} = run_task([])

    assert output =~ "Platform notice #{id} (raised "
    assert output =~ "Platform notices: 1 delivered"
    assert output =~ "None is waiting"
    assert [_bell] = Repo.all(Notification)
  end

  test "--dry-run sends nothing", %{id: id} do
    assert {:ok, output} = run_task(["--dry-run"])

    assert output =~ "#{id} (raised "
    assert output =~ "would be delivered"
    assert Repo.all(Notification) == []
  end

  test "exits non-zero when a notice could not be delivered", %{id: good} do
    # A notice whose site is gone: the delivery's read of it raises.
    broken = SecurityAlerts.insert_dispatch!("platform_notice")

    Repo.query!(
      "UPDATE security_alert_dispatches SET org_id = gen_random_uuid() WHERE id = $1::text::uuid",
      [broken]
    )

    assert {{:exit, {:shutdown, 1}}, output} = run_task([])

    assert output =~ "#{broken} (raised "
    assert output =~ "could not be delivered"
    assert output =~ "1 still waiting"
    # The other notice still went.
    assert output =~ "Platform notice #{good} (raised "
    assert Enum.all?(Repo.all(Notification), &(&1.content_id == good))
  end
end
