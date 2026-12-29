defmodule KilnCMS.Backups.Before.OrphansTest do
  @moduledoc """
  An editor operation whose job was killed before its own end ran (#3840,
  `KilnCMS.Backups.Before.Orphans`): a form its request closed is opened
  again, as the admin who asked, only when nothing deleted, changed or
  queued since says otherwise; a `:running` hold whose job is dead is
  `swept:killed` at once. The job's own `settled` and `started` marks, which
  tell a killed job from one that ended, are checked on stored jobs.

  `async: false`: sets `Application` env, as `OperationWorkerTest`.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query, only: [from: 2]
  import KilnCMS.Test.OperationHolds

  alias KilnCMS.{Accounts, Backups, CMS, Repo}
  alias KilnCMS.Backups.{Before, OperationHoldSweepWorker}
  alias KilnCMS.Backups.Before.{Operations, OperationWorker, Orphans}
  alias KilnCMS.Test.{FailingReads, ShadowTable}

  @moduletag :capture_log

  setup do
    before = Application.get_env(:kiln_cms, Before, [])
    on_exit(fn -> Application.put_env(:kiln_cms, Before, before) end)

    org = Accounts.default_org()
    :ok = Operations.subscribe(org.id)
    %{org: org, admin: KilnCMS.Test.BackupSchedules.user(:admin)}
  end

  # A form its delete request closed: inactive, changed `seconds_ago`.
  defp closed_form!(admin, seconds_ago \\ 120) do
    form = KilnCMS.FormFixtures.form!(%{}, actor: admin)
    form = CMS.update_form!(form, %{active: false}, actor: admin)
    at = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)

    {1, _} =
      Repo.update_all(from(f in "forms", where: f.id == type(^form.id, :binary_id)),
        set: [updated_at: at]
      )

    form
  end

  # A stored delete job for `form`, queued `seconds_ago`, in `state`.
  defp job!(org, form, actor, state, opts \\ []) do
    args =
      Map.merge(
        %{
          "operation" => "delete_form",
          "org_id" => org.id,
          "actor_id" => actor.id,
          "ref" => Ash.UUID.generate(),
          "form_id" => form && form.id,
          "detail" => 1,
          "was_active" => true,
          "marks" => true
        },
        Keyword.get(opts, :args, %{})
      )

    {:ok, job} = Oban.insert(OperationWorker.new(args))
    queued = DateTime.add(DateTime.utc_now(), -Keyword.get(opts, :queued, 100), :second)

    set =
      [state: state, inserted_at: queued, meta: Keyword.get(opts, :meta, %{})] ++
        case state do
          "executing" -> [attempted_at: Keyword.get(opts, :attempted_at, minutes_ago(160))]
          _ -> [attempted_at: queued]
        end

    {1, _} = Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: set)
    Repo.get!(Oban.Job, job.id)
  end

  defp minutes_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 60, :second)

  defp meta(job), do: Repo.get!(Oban.Job, job.id).meta

  # As the queue hands it over: attempted, attempt 1.
  defp attempted(job),
    do: %{Repo.get!(Oban.Job, job.id) | attempted_at: DateTime.utc_now(), attempt: 1}

  defp active?(form), do: CMS.get_form!(form.id, authorize?: false).active

  describe "a delete job killed before it deleted" do
    test "executing past its timeout: the form is reopened, the page told, the job swept",
         %{org: org, admin: admin} do
      form = closed_form!(admin)
      job = job!(org, form, admin, "executing")

      assert :ok = Orphans.run()

      assert active?(form)
      assert meta(job)["settled"] == "swept"
      form_id = form.id

      assert_received {:backup_operation,
                       %{
                         status: :failed,
                         reason: :killed,
                         operation: :delete_form,
                         form_id: ^form_id,
                         operation_failed: false
                       } = event}

      assert event.message == Before.describe(:killed)

      # Once: the next sweep leaves it.
      CMS.update_form!(CMS.get_form!(form.id, authorize?: false), %{active: false},
        authorize?: false
      )

      Orphans.run()
      refute active?(form)
      refute_received {:backup_operation, _}
    end

    test "discarded or cancelled, unsettled: reopened", %{org: org, admin: admin} do
      for state <- ["discarded", "cancelled"] do
        form = closed_form!(admin)
        job!(org, form, admin, state)
        Orphans.run()
        assert active?(form), state
      end
    end

    test "Empty trash: nothing to reopen, the page still told", %{org: org, admin: admin} do
      job =
        job!(org, nil, admin, "discarded",
          args: %{
            "operation" => "empty_trash",
            "cutoff" => DateTime.to_iso8601(DateTime.utc_now())
          }
        )

      Orphans.run()

      assert_received {:backup_operation,
                       %{status: :failed, reason: :killed, operation: :empty_trash}}

      assert meta(job)["settled"] == "swept"
    end
  end

  describe "left closed" do
    test "the form was changed after the request", %{org: org, admin: admin} do
      form = closed_form!(admin, 10)
      job = job!(org, form, admin, "discarded", queued: 600)

      Orphans.run()
      refute active?(form)
      assert meta(job)["settled"] == "swept"
      assert_received {:backup_operation, %{status: :failed, reason: :killed}}
    end

    test "its hold reached :running, or the operation failed: never undone",
         %{org: org, admin: admin} do
      for status <- [:running, :operation_failed] do
        form = closed_form!(admin)
        job = job!(org, form, admin, "discarded")

        hold!(status, nil, %{
          operation: :delete_form,
          operation_ref: job.args["ref"],
          org_id: org.id
        })

        Orphans.run()
        refute active?(form), inspect(status)
        assert meta(job)["settled"] == "swept"
      end
    end

    test "it started deleting without a hold: nothing undone, the page told part may be gone",
         %{org: org, admin: admin} do
      form = closed_form!(admin)
      job!(org, form, admin, "discarded", meta: %{"started" => true})

      Orphans.run()
      refute active?(form)

      assert_received {:backup_operation,
                       %{
                         status: :failed,
                         reason: :killed_running,
                         operation_failed: true,
                         backup_held: false
                       }}
    end

    test "a started operation's page hears whether a backup is held for it (#3852)",
         %{org: org, admin: admin} do
      for {status, held?} <- [
            running: true,
            operation_failed: true,
            succeeded: false,
            released: false
          ] do
        job = job!(org, closed_form!(admin), admin, "discarded", meta: %{"started" => true})

        hold!(status, nil, %{
          operation: :delete_form,
          operation_ref: job.args["ref"],
          org_id: org.id
        })

        Orphans.run()

        assert_received {:backup_operation, %{reason: :killed_running, backup_held: ^held?}},
                        inspect(status)
      end
    end

    test "the admin who asked isn't one any more", %{org: org, admin: admin} do
      form = closed_form!(admin)
      editor = KilnCMS.Test.BackupSchedules.user(:editor)
      job = job!(org, form, editor, "discarded")

      Orphans.run()
      refute active?(form)
      assert meta(job)["settled"] == "swept"
    end

    test "another delete of the form is queued", %{org: org, admin: admin} do
      form = closed_form!(admin)
      job!(org, form, admin, "discarded")
      job!(org, form, admin, "available", args: %{"was_active" => false})

      Orphans.run()
      refute active?(form)
    end

    test "whether another delete is queued can't be read: left for the next sweep (#3852)",
         %{org: org, admin: admin} do
      form = closed_form!(admin)
      job = job!(org, form, admin, "discarded")

      ShadowTable.shadow!("oban_jobs")
      Repo.query!("ALTER TABLE pg_temp.oban_jobs DROP COLUMN args CASCADE")
      Orphans.sweep_job(job)

      refute active?(form)
      refute_received {:backup_operation, _}

      metas = Repo.all(from(j in "oban_jobs", where: j.id == ^job.id, select: j.meta))
      assert metas == [%{}]

      ShadowTable.unshadow!()
      Orphans.run()
      assert active?(form)
    end
  end

  describe "a pass over more jobs than one page (#3852)" do
    # Deletes with no form recorded: handled, and only settled.
    defp jobs!(org, admin, n),
      do: for(_ <- 1..n, do: job!(org, nil, admin, "discarded", args: %{"was_active" => false}))

    defp swept(jobs), do: for(job <- jobs, do: meta(job)["settled"] == "swept")

    # A stored job of the sweep, as `perform/1` passes its id.
    defp sweep_job! do
      {:ok, job} = Oban.insert(OperationHoldSweepWorker.new(%{}, unique: false))
      job
    end

    test "handles them all", %{org: org, admin: admin} do
      jobs = jobs!(org, admin, 5)
      assert :ok = Orphans.run(page: 2)
      assert swept(jobs) == List.duplicate(true, 5)
    end

    test "jobs that keep being left don't keep a newer one from its turn",
         %{org: org, admin: admin} do
      # Its admin can't be read (no such id form), so it is never settled.
      stuck =
        for _ <- 1..3,
            do: job!(org, closed_form!(admin), admin, "discarded", args: %{"actor_id" => "nope"})

      form = closed_form!(admin)
      newer = job!(org, form, admin, "discarded")

      # No time: one job a pass, each pass going on after the last one.
      for {job, i} <- Enum.with_index(stuck) do
        sweep = sweep_job!()
        Orphans.run(job_id: sweep.id, budget_ms: 0, page: 2)
        assert meta(sweep) == %{"orphans_after" => job.id}, "pass #{i}"
        refute active?(form)
      end

      last = sweep_job!()
      Orphans.run(job_id: last.id, budget_ms: 0, page: 2)
      assert active?(form)
      assert meta(newer)["settled"] == "swept"
      assert swept(stuck) == [false, false, false]

      # Past the newest, it wraps round to the ones left.
      wrapped = sweep_job!()
      Orphans.run(job_id: wrapped.id, budget_ms: 0, page: 2)
      assert meta(wrapped) == %{"orphans_after" => hd(stuck).id}
    end

    test "a pass that got through them all starts the next at the oldest; one cut short " <>
           "goes on, then wraps round",
         %{org: org, admin: admin} do
      done = sweep_job!()
      Orphans.run(job_id: done.id)
      assert meta(done) == %{"orphans_after" => 0}

      [first, second, third] = jobs = jobs!(org, admin, 3)
      cut = sweep_job!()
      Operations.mark_job(cut.id, %{"orphans_after" => second.id})

      next = sweep_job!()
      Orphans.run(job_id: next.id, budget_ms: 0)
      assert swept([first, second, third]) == [false, false, true]

      after_that = sweep_job!()
      Orphans.run(job_id: after_that.id)
      assert swept(jobs) == [true, true, true]
      assert meta(after_that) == %{"orphans_after" => 0}
    end

    test "the sweep worker records it on its own job", _context do
      sweep = sweep_job!()
      assert :ok = perform_job(attempted(sweep), [])
      assert meta(sweep) == %{"orphans_after" => 0}
    end

    test "jobs that can't be read: the pass stops where it was", %{org: org, admin: admin} do
      [first | _] = jobs = jobs!(org, admin, 2)
      sweep_job!().id |> Operations.mark_job(%{"orphans_after" => first.id})
      next = sweep_job!()

      ShadowTable.shadow!("oban_jobs")
      Repo.query!("ALTER TABLE pg_temp.oban_jobs DROP COLUMN args CASCADE")
      assert :ok = Orphans.run(job_id: next.id)

      ShadowTable.unshadow!()
      assert swept(jobs) == [false, false]
    end
  end

  describe "not a killed job" do
    test "settled by its own end, running inside its timeout and margin, or from before marks",
         %{org: org, admin: admin} do
      cases = [
        job!(org, closed_form!(admin), admin, "discarded", meta: %{"settled" => true}),
        job!(org, closed_form!(admin), admin, "executing", attempted_at: minutes_ago(5)),
        job!(org, closed_form!(admin), admin, "executing", attempted_at: minutes_ago(151)),
        job!(org, closed_form!(admin), admin, "discarded", args: %{"marks" => nil})
      ]

      Orphans.run()

      for job <- cases do
        refute active?(%{id: job.args["form_id"]}), inspect(job.state)
        refute meta(job)["settled"] == "swept"
      end

      refute_received {:backup_operation, _}
    end

    test "dead?/1 follows the in-flight rule with a margin" do
      assert Operations.dead?(%{state: "discarded"})
      assert Operations.dead?(%{state: "cancelled"})
      assert Operations.dead?(%{state: "executing", attempted_at: minutes_ago(153)})
      refute Operations.dead?(%{state: "executing", attempted_at: minutes_ago(149)})
      refute Operations.dead?(%{state: "available", attempted_at: nil})
      refute Operations.dead?(%{state: "completed", attempted_at: minutes_ago(500)})
    end
  end

  describe "a :running hold whose job was killed" do
    test "is operation_failed, swept:killed, at once; the page told; the form stays closed",
         %{org: org, admin: admin} do
      form = closed_form!(admin)
      job = job!(org, form, admin, "executing")

      hold =
        hold!(:running, nil, %{
          operation: :delete_form,
          operation_ref: job.args["ref"],
          org_id: org.id
        })

      assert :ok = perform_job(OperationHoldSweepWorker, %{})

      swept = stored(hold)
      assert swept.status == :operation_failed
      assert swept.error == "swept:killed"
      refute active?(form)

      assert_received {:backup_operation,
                       %{
                         status: :failed,
                         reason: :killed_running,
                         operation_failed: true,
                         backup_held: true
                       }}

      # Once: the job's own sweep doesn't say it again.
      refute_received {:backup_operation, _}
      assert meta(job)["settled"] == "swept"

      # A late success still ends it, as after swept:stuck.
      assert {:ok, %{status: :succeeded}} = Before.succeed(swept)
    end

    test "a live job, one whose own end ran, or one from before marks: left to the 24 hours",
         %{org: org, admin: admin} do
      live = job!(org, closed_form!(admin), admin, "executing", attempted_at: minutes_ago(5))
      ended = job!(org, closed_form!(admin), admin, "discarded", meta: %{"settled" => true})
      # Queued before `marks`: it never stamps `settled`, so dead says nothing.
      legacy = job!(org, closed_form!(admin), admin, "discarded", args: %{"marks" => nil})

      holds =
        for job <- [live, ended, legacy] do
          hold!(:running, nil, %{
            operation: :delete_form,
            operation_ref: job.args["ref"],
            org_id: org.id
          })
        end

      assert :ok = OperationHoldSweepWorker.sweep(DateTime.utc_now())
      for hold <- holds, do: assert(stored(hold).status == :running)
    end
  end

  describe "the job's own marks" do
    test "an end that ran stamps settled; a refused job, on the stored job",
         %{org: org, admin: admin} do
      editor = KilnCMS.Test.BackupSchedules.user(:editor)
      form = KilnCMS.FormFixtures.form!(%{}, actor: admin)

      {:ok, job} =
        Oban.insert(
          OperationWorker.new(%{
            "operation" => "delete_form",
            "org_id" => org.id,
            "actor_id" => editor.id,
            "ref" => Ash.UUID.generate(),
            "form_id" => form.id,
            "was_active" => false,
            "marks" => true
          })
        )

      assert {:cancel, :not_an_admin} = perform_job(attempted(job), [])
      assert meta(job) == %{"settled" => true}
    end

    test "a deletion stamps started before it deletes, then settled", %{org: org, admin: admin} do
      Application.put_env(:kiln_cms, Before, empty_trash: false)

      {:ok, job} =
        Oban.insert(
          OperationWorker.new(%{
            "operation" => "empty_trash",
            "org_id" => org.id,
            "actor_id" => admin.id,
            "ref" => Ash.UUID.generate(),
            "cutoff" => DateTime.to_iso8601(DateTime.utc_now()),
            "marks" => true
          })
        )

      assert :ok = perform_job(attempted(job), [])
      assert meta(job) == %{"started" => true, "settled" => true}
    end

    test "a refusal whose reopen couldn't be decided isn't settled: the sweep opens the form " <>
           "(#3852)",
         %{org: org, admin: admin} do
      form = closed_form!(admin)
      job = job!(org, form, admin, "available")

      ShadowTable.shadow!("oban_jobs")
      Repo.query!("ALTER TABLE pg_temp.oban_jobs DROP COLUMN args CASCADE")
      assert {:cancel, :retried} = OperationWorker.perform(%{job | attempt: 2})
      metas = Repo.all(from(j in "oban_jobs", where: j.id == ^job.id, select: j.meta))
      assert metas == [%{"told" => true}]
      refute active?(form)
      assert_received {:backup_operation, %{status: :failed, reason: :retried}}

      ShadowTable.unshadow!()

      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
        set: [state: "cancelled", meta: %{"told" => true}]
      )

      Orphans.run()
      assert active?(form)
      assert meta(job)["settled"] == "swept"
      # The page heard why the first time, and not that a deploy stopped it.
      refute_received {:backup_operation, _}
    end

    test "an admin whose tier can't be read: the form is left to a sweep that can read it",
         %{org: org, admin: admin} do
      form = closed_form!(admin)
      asker = KilnCMS.Test.BackupSchedules.user(:viewer)

      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        organization_id: org.id,
        user_id: asker.id,
        role: :admin
      })

      job = job!(org, form, asker, "available")

      FailingReads.error_reads(:org_membership, fn ->
        assert {:cancel, {:read_actor, _kind}} = OperationWorker.perform(job)
      end)

      refute active?(form)
      refute Map.has_key?(meta(job), "settled")
      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "cancelled"])

      # Nor does a sweep that can't read it settle the job.
      FailingReads.error_reads(:org_membership, fn -> Orphans.run() end)
      refute active?(form)
      refute Map.has_key?(meta(job), "settled")

      Orphans.run()
      assert active?(form)
    end

    test "a refusal whose reopen the database fails is left to the sweep too (#3852)",
         %{org: org, admin: admin} do
      form = closed_form!(admin)
      job = job!(org, form, admin, "available")

      ShadowTable.shadow_refusing!("forms", "UPDATE", "id")
      assert {:cancel, :retried} = OperationWorker.perform(%{job | attempt: 2})
      assert meta(job) == %{"told" => true}

      ShadowTable.unshadow!()
      refute active?(form)
      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: "cancelled"])
      Orphans.run()
      assert active?(form)
    end

    test "a refused job leaves the form closed while another delete of it is queued (#3852)",
         %{org: org, admin: admin} do
      form = closed_form!(admin)
      refused = job!(org, form, admin, "executing", attempted_at: DateTime.utc_now())
      job!(org, form, admin, "available")

      assert {:cancel, :retried} = OperationWorker.perform(%{refused | attempt: 2})
      refute active?(form)
      assert meta(refused)["settled"] == true
    end

    test "a job never stored (no id) is left alone" do
      assert Operations.mark_job(nil, %{"settled" => true}) == :ok
    end

    test "a request queues its job with marks", %{org: org, admin: admin} do
      Application.put_env(:kiln_cms, Before, [])
      backups = Application.get_env(:kiln_cms, Backups, [])
      on_exit(fn -> Application.put_env(:kiln_cms, Backups, backups) end)
      Application.put_env(:kiln_cms, Backups, Keyword.merge(backups, enabled: true))

      form = KilnCMS.FormFixtures.form!(%{}, actor: admin)

      CMS.create_form_submission!(%{form_id: form.id, data: %{"email" => "a@example.com"}},
        authorize?: false,
        tenant: org.id
      )

      assert {:queued, _ref} = Operations.request(:delete_form, form, org, admin)
      assert [%{args: %{"marks" => true}}] = all_enqueued(worker: OperationWorker)
    end
  end
end
