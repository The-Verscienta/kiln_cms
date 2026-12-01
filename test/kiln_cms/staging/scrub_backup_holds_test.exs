defmodule KilnCMS.Staging.ScrubBackupHoldsTest do
  @moduledoc """
  A staging clone carries none of production's pre-operation backup holds
  (#2228): the scrub deletes the rows and the jobs queued for them, and
  nothing removes the `.keep` they name.

  `async: false`: points the VM-wide backup directory at a temporary one.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Staging.Scrub

  @moduletag :capture_log

  # #2228: the copied row names production's set and the token of its
  # `.keep`, which a clone that can reach that directory would match.
  test "purges the backup holds, and never touches a `.keep` they name" do
    dir = Path.join(System.tmp_dir!(), "kiln_scrub_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "db"))
    {:ok, dir_id} = KilnCMS.Backups.DirId.local(dir)
    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.put(original, :dir, dir))

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      File.rm_rf!(dir)
    end)

    stamp = "20260101-000000"
    keep = KilnCMS.Backups.Before.Keep.path(dir, stamp)

    token = KilnCMS.Backups.Before.Keep.token(:hold)
    {:ok, :created} = KilnCMS.Backups.Before.Keep.publish(keep, token)

    # One hold has a stamp, ever: the others hold other sets. `:succeeded`
    # is what would let its release job delete the file.
    for {status, stamp} <- [
          {:succeeded, stamp},
          {:running, "20260101-000001"},
          {:operation_failed, "20260101-000002"}
        ] do
      hold =
        Ash.Seed.seed!(KilnCMS.Backups.OperationHold, %{
          operation: :empty_trash,
          status: status,
          stamp: stamp,
          dir_id: dir_id,
          org_id: KilnCMS.Accounts.default_org_id(),
          keep_token: token
        })

      Oban.insert!(KilnCMS.Backups.OperationHoldKeepWorker.release_job(hold))
    end

    summary = Scrub.run([])

    assert summary.backup_operation_holds_purged == 3
    assert KilnCMS.Repo.aggregate(KilnCMS.Backups.OperationHold, :count) == 0
    assert File.read!(keep) == token
    assert File.lstat!(keep, time: :posix).mtime == KilnCMS.Backups.Before.Keep.mtime()

    assert KilnCMS.Repo.aggregate(Oban.Job, :count) == 0
    assert :ok = KilnCMS.Backups.OperationHoldSweepWorker.sweep(DateTime.utc_now())
    assert File.read!(keep) == token
  end
end
