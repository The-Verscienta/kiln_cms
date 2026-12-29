defmodule KilnCMS.Backups.Before.OperationsTest do
  @moduledoc """
  What a delete request does with a form an earlier delete left closed, and
  with a database that doesn't answer (#3852,
  `KilnCMS.Backups.Before.Operations.request/4`).

  `async: false`: sets `Application` env, as `OperationWorkerTest`.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query, only: [from: 2]
  import KilnCMS.Test.OperationHolds

  alias KilnCMS.{Accounts, Backups, CMS, Repo}
  alias KilnCMS.Backups.Before
  alias KilnCMS.Backups.Before.{Operations, OperationWorker, Orphans}
  alias KilnCMS.Test.{FailingReads, ShadowTable}

  @moduletag :capture_log

  setup do
    before = Application.get_env(:kiln_cms, Before, [])
    backups = Application.get_env(:kiln_cms, Backups, [])

    on_exit(fn ->
      Application.put_env(:kiln_cms, Before, before)
      Application.put_env(:kiln_cms, Backups, backups)
    end)

    Application.put_env(:kiln_cms, Before, [])
    Application.put_env(:kiln_cms, Backups, Keyword.merge(backups, enabled: true))

    org = Accounts.default_org()
    admin = KilnCMS.Test.BackupSchedules.user(:admin)
    form = KilnCMS.FormFixtures.form!(%{}, actor: admin)

    CMS.create_form_submission!(%{form_id: form.id, data: %{"email" => "a@example.com"}},
      authorize?: false,
      tenant: org.id
    )

    %{org: org, admin: admin, form: form}
  end

  defp request(%{org: org, admin: admin, form: form}),
    do: Operations.request(:delete_form, reload(form), org, admin)

  defp reload(form), do: CMS.get_form!(form.id, authorize?: false)
  defp active?(form), do: reload(form).active

  defp job(ref) do
    {:ok, job} = Operations.job_for_ref(ref)
    job
  end

  # `ref`'s job, killed `minutes` after it started, the form last changed as
  # long ago.
  defp kill!(ref, form, minutes) do
    at = DateTime.add(DateTime.utc_now(), -minutes * 60, :second)

    Repo.update_all(from(j in Oban.Job, where: j.id == ^job(ref).id),
      set: [state: "executing", attempted_at: at, inserted_at: at]
    )

    touched!(form, minutes)
  end

  defp touched!(form, minutes) do
    at = DateTime.add(DateTime.utc_now(), -minutes * 60, :second)

    {1, _} =
      Repo.update_all(from(f in "forms", where: f.id == type(^form.id, :binary_id)),
        set: [updated_at: at]
      )
  end

  # Every query this process makes while `fun` runs: `{sql, params}`.
  defp queries(fun) do
    me = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:kiln_cms, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == me, do: send(me, {id, meta.query, meta.params})
      end,
      nil
    )

    fun.()
    :telemetry.detach(id)
    drain(id, [])
  end

  defp drain(id, acc) do
    receive do
      {^id, query, params} -> drain(id, [{query, params} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp unreadable_jobs! do
    ShadowTable.shadow!("oban_jobs")
    Repo.query!("ALTER TABLE pg_temp.oban_jobs DROP COLUMN args CASCADE")
  end

  describe "a second request once the first job was killed" do
    setup ctx do
      assert {:queued, first} = request(ctx)
      refute active?(ctx.form)
      assert job(first).args["was_active"]
      # Past its timeout, and not yet dead to the sweep.
      kill!(first, ctx.form, 151)
      %{first: first}
    end

    test "carries was_active on: its refusal opens the form again", ctx do
      assert {:queued, second} = request(ctx)
      assert job(second).args["was_active"] == true

      # The first job's sweep leaves the form to the second.
      kill!(ctx.first, ctx.form, 153)
      Orphans.run()
      assert job(ctx.first).meta["settled"] == "swept"
      refute active?(ctx.form)

      assert {:cancel, :retried} = OperationWorker.perform(%{job(second) | attempt: 2})
      assert active?(ctx.form)
    end

    test "carries it on to a third", ctx do
      assert {:queued, second} = request(ctx)
      kill!(second, ctx.form, 151)
      assert {:queued, third} = request(ctx)
      assert job(third).args["was_active"] == true
    end

    test "not when someone changed the form since", ctx do
      touched!(ctx.form, 5)
      assert {:queued, second} = request(ctx)
      assert job(second).args["was_active"] == false
    end

    test "not when the first started deleting, by its mark or its hold", ctx do
      Operations.mark_job(job(ctx.first).id, %{"started" => true})
      assert {:queued, second} = request(ctx)
      assert job(second).args["was_active"] == false
    end

    test "not when a hold of the first reached :running", ctx do
      hold!(:running, nil, %{
        operation: :delete_form,
        operation_ref: ctx.first,
        org_id: ctx.org.id
      })

      assert {:queued, second} = request(ctx)
      assert job(second).args["was_active"] == false
    end

    test "not when the first ended itself", ctx do
      Operations.mark_job(job(ctx.first).id, %{"settled" => true})
      assert {:queued, second} = request(ctx)
      assert job(second).args["was_active"] == false
    end

    test "another form's killed delete says nothing about this one", ctx do
      other = KilnCMS.FormFixtures.form!(%{active: false}, actor: ctx.admin)

      CMS.create_form_submission!(%{form_id: other.id, data: %{"email" => "a@example.com"}},
        authorize?: false,
        tenant: ctx.org.id
      )

      assert {:queued, ref} = request(%{ctx | form: other})
      assert job(ref).args["was_active"] == false
    end
  end

  describe "a request that is refused leaves the form as it was" do
    test "one already queued for it, asked from a page that still shows it open", ctx do
      stale = reload(ctx.form)
      assert {:queued, _ref} = request(ctx)
      assert {:error, :in_flight} = Operations.request(:delete_form, stale, ctx.org, ctx.admin)
      refute active?(ctx.form)
      assert length(all_enqueued(worker: OperationWorker)) == 1
    end

    test "three operations already waiting", ctx do
      for _ <- 1..3, do: hold!(:waiting)
      before = reload(ctx.form)
      assert {:error, :busy} = request(ctx)
      assert reload(ctx.form).updated_at == before.updated_at
      assert active?(ctx.form)
    end

    test "the jobs can't be read: refused, never taken for none", ctx do
      unreadable_jobs!()
      assert Operations.in_flight(ctx.org.id) == :error

      assert {:error, {:read_jobs, _} = reason} = request(ctx)
      assert active?(ctx.form)
      assert Before.describe(reason) =~ "The database couldn't be read"

      assert {:error, :unreadable} =
               Operations.reopen_form(ctx.form.id, ctx.org, ctx.admin)
    end

    test "closing it fails: an error of the write's own, and no job", ctx do
      ShadowTable.shadow_refusing!("forms", "UPDATE", "id")
      assert {:error, %{__exception__: true}} = request(ctx)
      assert all_enqueued(worker: OperationWorker) == []
      assert active?(ctx.form)
    end

    test "the admin's tier can't be read, at any point of the request", ctx do
      asker = KilnCMS.Test.BackupSchedules.user(:viewer)

      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        organization_id: ctx.org.id,
        user_id: asker.id,
        role: :admin
      })

      # Another form's request, to count the reads one makes.
      other = KilnCMS.FormFixtures.form!(%{}, actor: ctx.admin)

      CMS.create_form_submission!(%{form_id: other.id, data: %{"email" => "a@example.com"}},
        authorize?: false,
        tenant: ctx.org.id
      )

      ask = fn form ->
        try do
          request(%{ctx | admin: asker, form: form})
        rescue
          error -> {:raised, error.__struct__}
        end
      end

      reads = FailingReads.count_reads(:org_membership, fn -> {:queued, _} = ask.(other) end)
      queued = length(all_enqueued(worker: OperationWorker))

      results =
        for n <- 1..reads do
          result = FailingReads.error_reads(:org_membership, fn -> ask.(ctx.form) end, only: n)
          assert active?(ctx.form), "left closed though read #{n} failed"
          assert length(all_enqueued(worker: OperationWorker)) == queued
          result
        end

      # Never `{:error, :forbidden}`, what somebody who is no admin gets.
      assert results == [
               # The check that the asker is an admin.
               {:raised, KilnCMS.Accounts.Scoping.LookupError},
               {:raised, KilnCMS.Accounts.Scoping.LookupError},
               # The policies of the reads and writes it makes as them.
               {:raised, Ash.Error.Unknown},
               {:raised, Ash.Error.Unknown},
               # The look for work already queued, under the lock.
               {:error, {:read_jobs, "database"}},
               {:error, {:read_jobs, "database"}}
             ]

      assert {:queued, _ref} = ask.(ctx.form)
    end

    test "an editor", ctx do
      editor = KilnCMS.Test.BackupSchedules.user(:editor)

      assert {:error, :forbidden} =
               Operations.request(:delete_form, reload(ctx.form), ctx.org, editor)

      assert active?(ctx.form)
    end
  end

  test "a request and a reopen look for the form's deletes under one lock", ctx do
    first_two = fn fun ->
      for {sql, params} <- queries(fun),
          sql =~ "pg_advisory_xact_lock(hashtextextended" or sql =~ ~s(FROM "oban_jobs"),
          do: if(sql =~ "advisory", do: {:lock, params}, else: :jobs)
    end

    key = ["kiln:backup_operation:form:#{ctx.form.id}"]

    assert [{:lock, ^key}, :jobs | _] =
             first_two.(fn -> assert {:queued, _ref} = request(ctx) end)

    assert [{:lock, ^key}, :jobs | _] =
             first_two.(fn ->
               assert {:ok, :deleting} =
                        Operations.reopen_form(ctx.form.id, ctx.org, ctx.admin)
             end)

    refute active?(ctx.form)
  end

  test "in_flight/1 lists its own site's operations only", ctx do
    assert {:queued, ref} = request(ctx)
    form_id = ctx.form.id

    assert {:ok, [%{ref: ^ref, operation: :delete_form, form_id: ^form_id}]} =
             Operations.in_flight(ctx.org.id)

    assert Operations.in_flight(Ash.UUID.generate()) == {:ok, []}
  end
end
