defmodule KilnCMS.Backups.Before.OperationWorkerTest do
  @moduledoc """
  The job behind Empty trash and deleting a form with submissions (#2228
  part 3, `KilnCMS.Backups.Before.OperationWorker`): it holds a backup before
  it deletes, deletes nothing a held backup doesn't cover, refuses a retry,
  a late start and an admin who isn't one any more, and caps its backups.

  The backup is a finished run in a temporary backup directory
  (`KilnCMS.Test.OperationHolds.backup_set!/3`), reused as
  `BACKUP_BEFORE_<OP>_REUSE_MINUTES` allows: the real chain is
  `OperationHoldChainTest`'s.

  `async: false`: points the VM-wide backup directory at a temporary one and
  sets `Application` env.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query, only: [from: 2]
  import KilnCMS.Test.OperationHolds

  alias KilnCMS.{Accounts, Backups, CMS, Repo}
  alias KilnCMS.Backups.{Before, DirId}
  alias KilnCMS.Backups.Before.{Operations, OperationWorker}
  alias KilnCMS.Test.FailingReads

  @moduletag :capture_log

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_opw_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "db"))
    {:ok, dir_id} = DirId.local(dir)

    backups = Application.get_env(:kiln_cms, Backups, [])
    before = Application.get_env(:kiln_cms, Before, [])
    worker = Application.get_env(:kiln_cms, OperationWorker, [])

    Application.put_env(:kiln_cms, Backups, Keyword.merge(backups, dir: dir, enabled: true))
    Application.put_env(:kiln_cms, Before, [])
    Application.put_env(:kiln_cms, OperationWorker, poll_ms: 5, wait_ms: 200)

    on_exit(fn ->
      File.chmod(Path.join(dir, "db"), 0o700)
      File.rm_rf!(dir)
      Application.put_env(:kiln_cms, Backups, backups)
      Application.put_env(:kiln_cms, Before, before)
      Application.put_env(:kiln_cms, OperationWorker, worker)
    end)

    org = Accounts.default_org()
    :ok = Operations.subscribe(org.id)

    %{dir_id: dir_id, org: org, admin: KilnCMS.Test.BackupSchedules.user(:admin)}
  end

  defp put_before!(opts) do
    Application.put_env(:kiln_cms, Before, opts)
  end

  # A page trashed `seconds` ago.
  defp trashed!(actor, seconds) do
    page =
      CMS.create_page!(
        %{title: "Old", slug: "opw-#{System.unique_integer([:positive])}"},
        actor: actor
      )

    :ok = CMS.destroy_page!(page, actor: actor)
    at = DateTime.add(DateTime.utc_now(), -seconds, :second)

    {1, _} =
      Repo.update_all(from(p in "pages", where: p.id == type(^page.id, :binary_id)),
        set: [archived_at: at]
      )

    page
  end

  defp trashed?(page, org, actor) do
    query = [filter: [id: page.id], select: [:id]]
    CMS.list_trashed_pages!(actor: actor, tenant: org, query: query) != []
  end

  # An admin of this site by membership alone.
  defp site_admin!(org) do
    user = KilnCMS.Test.BackupSchedules.user(:viewer)

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: org.id,
      user_id: user.id,
      role: :admin
    })

    user
  end

  defp empty_args(org, actor, extra \\ %{}) do
    Map.merge(
      %{
        "operation" => "empty_trash",
        "org_id" => org.id,
        "actor_id" => actor.id,
        "ref" => Ash.UUID.generate(),
        "cutoff" => DateTime.to_iso8601(DateTime.utc_now())
      },
      extra
    )
  end

  defp holds_for(ref),
    do: Backups.list_backup_operation_holds_for_operation!(ref, actor: Backups.system())

  defp form_with_submission!(actor, org, inserted_seconds_ago) do
    form = KilnCMS.FormFixtures.form!(%{}, actor: actor)

    entry =
      CMS.create_form_submission!(%{form_id: form.id, data: %{"email" => "a@example.com"}},
        authorize?: false,
        tenant: org.id
      )

    at = DateTime.add(DateTime.utc_now(), -inserted_seconds_ago, :second)

    {1, _} =
      Repo.update_all(
        from(s in "form_submissions", where: s.id == type(^entry.id, :binary_id)),
        set: [inserted_at: at]
      )

    form
  end

  defp form_args(form, org, actor, extra \\ %{}) do
    Map.merge(
      %{
        "operation" => "delete_form",
        "org_id" => org.id,
        "actor_id" => actor.id,
        "ref" => Ash.UUID.generate(),
        "form_id" => form.id,
        "detail" => 1,
        "was_active" => true
      },
      extra
    )
  end

  defp form_exists?(form), do: match?({:ok, %{}}, CMS.get_form(form.id, authorize?: false))

  describe "Empty trash" do
    test "holds a recent backup, deletes what it covers, keeps what it doesn't, ends the hold",
         %{dir_id: dir_id, org: org, admin: admin} do
      old = trashed!(admin, 600)
      backup_set!(dir_id, stamp!())
      # Trashed after the backup started (less than its minute's margin).
      recent = trashed!(admin, 0)
      args = empty_args(org, admin)

      assert :ok = perform_job(OperationWorker, args)

      refute trashed?(old, org, admin)
      assert trashed?(recent, org, admin)
      assert [%{status: :succeeded, reused: true}] = holds_for(args["ref"])

      assert_received {:backup_operation, %{status: :waiting, attempt: 1}}
      assert_received {:backup_operation, %{status: :running}}
      assert_received {:backup_operation, %{status: :done, result: %{purged: 1}} = done}
      refute Map.has_key?(done, :unheld)
    end

    test "a second attempt deletes nothing and opens no hold", %{org: org, admin: admin} do
      page = trashed!(admin, 600)
      args = empty_args(org, admin)

      assert {:cancel, :retried} = perform_job(OperationWorker, args, attempt: 2)
      assert trashed?(page, org, admin)
      assert holds_for(args["ref"]) == []
      assert_received {:backup_operation, %{status: :failed, reason: :retried}}
    end

    test "a job that starts more than 10 minutes late deletes nothing",
         %{org: org, admin: admin} do
      page = trashed!(admin, 600)
      args = empty_args(org, admin)
      late = DateTime.add(DateTime.utc_now(), -11 * 60, :second)

      assert {:cancel, :expired} = perform_job(OperationWorker, args, inserted_at: late)
      assert trashed?(page, org, admin)
      assert holds_for(args["ref"]) == []
    end

    test "an admin who isn't one any more, or whose account is gone, deletes nothing",
         %{org: org, admin: admin} do
      page = trashed!(admin, 600)
      editor = KilnCMS.Test.BackupSchedules.user(:editor)

      assert {:cancel, :not_an_admin} = perform_job(OperationWorker, empty_args(org, editor))

      assert {:cancel, :no_account} =
               perform_job(OperationWorker, empty_args(org, %{id: Ash.UUID.generate()}))

      assert {:cancel, :malformed} =
               perform_job(OperationWorker, Map.delete(empty_args(org, admin), "ref"))

      assert trashed?(page, org, admin)
    end

    test "an admin whose tier can't be read deletes nothing, and isn't called demoted",
         %{org: org, admin: admin} do
      page = trashed!(admin, 600)
      args = empty_args(org, site_admin!(org))

      assert {:cancel, {:read_actor, _kind} = reason} =
               FailingReads.error_reads(:org_membership, fn ->
                 perform_job(OperationWorker, args)
               end)

      assert Before.describe(reason) =~ "The database couldn't be read"
      assert trashed?(page, org, admin)
    end

    test "backups off before Empty trash: deletes without a hold, and says so",
         %{org: org, admin: admin} do
      put_before!(empty_trash: false)
      page = trashed!(admin, 600)
      args = empty_args(org, admin)

      assert :ok = perform_job(OperationWorker, args)
      refute trashed?(page, org, admin)
      assert holds_for(args["ref"]) == []

      assert_received {:backup_operation,
                       %{status: :done, unheld: {:skipped, :operation_off}, result: %{purged: 1}}}
    end

    test "never a fourth backup: blocked, unless the override names the operation",
         %{org: org, admin: admin} do
      page = trashed!(admin, 600)
      args = empty_args(org, admin)
      for _ <- 1..3, do: hold!(:backup_failed, nil, %{operation_ref: args["ref"]})

      assert {:cancel, :too_many_backups} = perform_job(OperationWorker, args)
      assert trashed?(page, org, admin)

      assert_received {:backup_operation, %{status: :failed, reason: :too_many_backups} = failed}
      assert failed.message == Before.describe(:too_many_backups)

      put_before!(allow_failure: [:empty_trash])
      assert :ok = perform_job(OperationWorker, args)
      refute trashed?(page, org, admin)

      assert_received {:backup_operation,
                       %{status: :done, unheld: {:overridden, :too_many_backups}}}
    end

    test "three operations' holds still open: refused as busy, nothing deleted",
         %{org: org, admin: admin} do
      page = trashed!(admin, 600)
      for _ <- 1..Operations.max_active(), do: hold!(:waiting)

      assert {:cancel, :busy} = perform_job(OperationWorker, empty_args(org, admin))
      assert trashed?(page, org, admin)
      assert Operations.busy?()
    end
  end

  describe "deleting a form with submissions" do
    test "a held backup that has its submissions: the form is deleted",
         %{dir_id: dir_id, org: org, admin: admin} do
      form = form_with_submission!(admin, org, 600)
      backup_set!(dir_id, stamp!())
      args = form_args(form, org, admin)

      assert :ok = perform_job(OperationWorker, args)
      refute form_exists?(form)
      assert [%{status: :succeeded}] = holds_for(args["ref"])
      assert_received {:backup_operation, %{status: :done, result: :deleted}}
    end

    test "a submission newer than the backup: that hold is refused, and with no other " <>
           "backup in time the form is kept and opened again",
         %{dir_id: dir_id, org: org, admin: admin} do
      form = form_with_submission!(admin, org, 0)
      {:ok, form} = CMS.update_form(form, %{active: false}, actor: admin)
      backup_set!(dir_id, stamp!())
      args = form_args(form, org, admin)

      assert {:cancel, _reason} = perform_job(OperationWorker, args)
      assert form_exists?(form)
      assert {:ok, %{active: true}} = CMS.get_form(form.id, authorize?: false)

      assert [%{status: :abandoned, error: "refused:not_covered"} | _] =
               Enum.sort_by(holds_for(args["ref"]), & &1.inserted_at, DateTime)

      refute_received {:backup_operation, %{status: :running}}
    end
  end

  describe "a deletion that fails says whether a backup is held for it (#3852)" do
    test "held: kept until a platform admin releases it", %{
      dir_id: dir_id,
      org: org,
      admin: admin
    } do
      form = form_with_submission!(admin, org, 600)
      backup_set!(dir_id, stamp!())
      KilnCMS.Test.ShadowTable.shadow_refusing!("forms", "DELETE", "id")
      args = form_args(form, org, admin)

      assert {:error, _} = perform_job(OperationWorker, args)
      assert [%{status: :operation_failed}] = holds_for(args["ref"])

      assert_received {:backup_operation,
                       %{status: :failed, operation_failed: true, backup_held: true} = event}

      assert event.message =~ "is kept until a platform admin releases it"
    end

    test "backups off for it: none is", %{org: org, admin: admin} do
      put_before!(delete_form: false)
      form = form_with_submission!(admin, org, 600)
      KilnCMS.Test.ShadowTable.shadow_refusing!("forms", "DELETE", "id")
      args = form_args(form, org, admin)

      assert {:error, _} = perform_job(OperationWorker, args)
      assert holds_for(args["ref"]) == []

      assert_received {:backup_operation,
                       %{status: :failed, operation_failed: true, backup_held: false} = event}

      assert event.message =~ "no backup is kept for it"
    end

    test "nothing deleted: none is", %{org: org, admin: admin} do
      assert {:cancel, :retried} =
               OperationWorker.perform(%Oban.Job{args: empty_args(org, admin), attempt: 2})

      assert_received {:backup_operation,
                       %{status: :failed, operation_failed: false, backup_held: false}}
    end
  end

  describe "a job killed mid-wait (a deploy, its timeout)" do
    test "is in flight while it runs, and not once past its timeout",
         %{org: org, admin: admin} do
      {:ok, job} = Oban.insert(OperationWorker.new(empty_args(org, admin)))
      ref = job.args["ref"]

      execute = fn minutes_ago ->
        at = DateTime.add(DateTime.utc_now(), -minutes_ago * 60, :second)

        {1, _} =
          Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
            set: [state: "executing", attempted_at: at]
          )
      end

      execute.(5)
      assert {:ok, [%{ref: ^ref}]} = Operations.in_flight(org.id)

      execute.(151)
      assert Operations.in_flight(org.id) == {:ok, []}
      refute Operations.busy?()
    end
  end
end
