defmodule KilnCMS.Readback.SweepWorkerTest do
  @moduledoc """
  Checks nobody is looking after, and what the sweep makes of each (#3951).
  """
  use KilnCMS.DataCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.ReadbackFixtures

  alias KilnCMS.CMS
  alias KilnCMS.Readback.{CheckWorker, OpenWorker, SweepWorker}

  setup do
    stub_hook()
    # No look is made by a sweep: one would be reported as `{:looked, _}`.
    serve({200, ""})
    admin = user(:admin)
    endpoint = endpoint!(admin)
    %{admin: admin, endpoint: endpoint, target: target!(endpoint, admin)}
  end

  defp sweep do
    assert :ok = perform_job(SweepWorker, %{})
    refute_received {:looked, _conn}
  end

  defp jobs(check),
    do: all_enqueued(worker: CheckWorker, args: %{check_id: check.id})

  defp ago(amount, unit), do: DateTime.add(DateTime.utc_now(), -amount, unit)

  # A check still waiting, whose delivery then came to `delivery`, unannounced.
  defp untold!(ctx, delivery, check \\ %{}) do
    page = page!(ctx.admin)
    opened = last_check(page)
    assert opened.state == :waiting

    opened.delivery_id
    |> CMS.get_webhook_delivery!(authorize?: false)
    |> Ash.Seed.update!(delivery)

    Ash.Seed.update!(opened, Map.merge(%{inserted_at: ago(11, :minute)}, check))
  end

  # An acknowledged check, whose job is then gone.
  defp lost!(ctx, check \\ %{}) do
    page = page!(ctx.admin)
    deliver()

    check =
      Ash.Seed.update!(last_check(page), Map.merge(%{next_look_at: ago(31, :minute)}, check))

    assert [job] = jobs(check)
    KilnCMS.Repo.delete!(job)
    check
  end

  describe "a delivery nobody told the check about" do
    test "succeeded: the check is acknowledged then, and looked at", ctx do
      at = ago(20, :minute)
      check = untold!(ctx, %{status: :succeeded, delivered_at: at})

      sweep()
      assert %{state: :acknowledged, acknowledged_at: ^at, settled_at: nil} = reload(check)
      assert [_job] = jobs(check)

      sweep()
      assert [_job] = jobs(check)
    end

    test "was given up on: so is the check", ctx do
      check = untold!(ctx, %{status: :failed})
      sweep()
      assert %{state: :not_delivered, settled_at: %DateTime{}} = reload(check)
      assert jobs(check) == []
    end

    test "is still being tried: the check waits", ctx do
      check = untold!(ctx, %{status: :pending})
      sweep()
      assert %{state: :waiting, settled_at: nil} = reload(check)
    end

    test "has just finished: left to whoever is about to say so", ctx do
      check = untold!(ctx, %{status: :succeeded}, %{inserted_at: ago(5, :minute)})
      sweep()
      assert %{state: :waiting} = reload(check)
    end

    test "went with its endpoint: the check is superseded", ctx do
      check = untold!(ctx, %{status: :succeeded})
      CMS.destroy_webhook_endpoint!(ctx.endpoint, actor: ctx.admin)
      sweep()
      assert %{state: :superseded, settled_at: %DateTime{}} = reload(check)
    end

    test "succeeded too long ago, or never came to anything: settled, still waiting", ctx do
      stale = untold!(ctx, %{status: :succeeded, delivered_at: ago(25, :hour)})
      stuck = untold!(ctx, %{status: :pending}, %{transitioned_at: ago(8, :day)})
      sweep()

      for check <- [stale, stuck] do
        assert %{state: :waiting, settled_at: %DateTime{}} = reload(check)
        assert jobs(check) == []
      end
    end

    test "was pruned: settled, still waiting", ctx do
      check = untold!(ctx, %{status: :succeeded}, %{delivery_id: nil})
      sweep()
      assert %{state: :waiting, settled_at: %DateTime{}} = reload(check)
    end

    test "when the job that opened the check died before reading it back", ctx do
      page = page!(ctx.admin)
      check = untold!(ctx, %{status: :succeeded, delivered_at: ago(1, :minute)})

      # Its retry leaves a check that exists alone.
      assert :ok =
               perform_job(OpenWorker, %{
                 event: check.event,
                 org_id: check.org_id,
                 delivery_ids: [check.delivery_id],
                 propagation_id: nil,
                 transitioned_at: check.transitioned_at,
                 transition: %{
                   kind: "publish",
                   document_id: check.document_id,
                   revision: check.expected_revision,
                   slug: page.slug,
                   locale: page.locale,
                   public?: true,
                   folded?: false
                 }
               })

      assert %{state: :waiting} = reload(check)
      sweep()
      assert %{state: :acknowledged} = reload(check)
    end
  end

  describe "a look that is overdue" do
    test "with no job left is queued again, once", ctx do
      check = lost!(ctx)
      window = schedule_window(&sweep/0, 0)
      assert [%{scheduled_at: at}] = jobs(check)
      check = reload(check)
      assert %{state: :acknowledged, looks: 0, settled_at: nil, next_look_at: ^at} = check
      assert DateTime.to_unix(at, :microsecond) in window

      sweep()
      assert [_job] = jobs(check)
    end

    test "after a job that used its attempts, the same", ctx do
      check = lost!(ctx, %{state: :stale, looks: 3})
      {:ok, job} = CheckWorker.enqueue(check)
      KilnCMS.Repo.update!(Ecto.Changeset.change(job, state: "discarded"))

      sweep()
      assert %{state: :stale, looks: 3} = reload(check)
      assert [_job] = jobs(check)
    end

    test "with a job that still runs, or is only late, is left alone", ctx do
      for state <- ~w(available scheduled executing retryable) do
        check = lost!(ctx)
        {:ok, job} = CheckWorker.enqueue(check)
        job = KilnCMS.Repo.update!(Ecto.Changeset.change(job, state: state))

        sweep()
        assert reload(check).next_look_at == check.next_look_at

        # Nor can one be added past the sweep's own question.
        assert {:ok, %{conflict?: true, id: id}} = CheckWorker.enqueue(check)
        assert id == job.id
      end
    end

    test "of two sweeps that read the same plan, one queues it", ctx do
      check = lost!(ctx)

      requeue =
        &CMS.requeue_readback_check(
          check,
          %{next_look_at: &1},
          KilnCMS.Readback.opts(check.org_id)
        )

      assert {:ok, _} = requeue.(DateTime.utc_now())
      assert {:error, error} = requeue.(DateTime.utc_now())
      assert KilnCMS.Readback.stale?(error)
      assert [_job] = jobs(check)
    end

    test "by less than half an hour is not lost", ctx do
      check = lost!(ctx, %{next_look_at: ago(29, :minute)})
      sweep()
      assert jobs(check) == []
    end

    test "a day after the 2xx is settled as it was, with no look", ctx do
      for state <- [:acknowledged, :stale, :unreachable, :unsupported] do
        check = lost!(ctx, %{state: state, acknowledged_at: ago(25, :hour)})
        sweep()
        assert %{state: ^state, settled_at: %DateTime{}, next_look_at: nil} = reload(check)
        assert jobs(check) == []
      end
    end

    test "and a job that only got its turn then makes no request", ctx do
      page = page!(ctx.admin)
      deliver()
      serve(shows(page))
      check = Ash.Seed.update!(last_check(page), %{acknowledged_at: ago(25, :hour)})

      assert {:ok, %{state: :acknowledged, looks: 0, settled_at: %DateTime{}}} = look(check)
      refute_received {:looked, _conn}
    end
  end

  test "what is settled or on its way is not touched", ctx do
    page = verified_page!(ctx.admin)
    edited = CMS.update_page!(page, %{title: "Edited"}, actor: ctx.admin)
    deliver()
    flush_looks()
    before = checks_of(edited)
    assert [%{state: :verified}, %{state: :acknowledged}] = before

    sweep()
    assert Enum.map(checks_of(edited), & &1.updated_at) == Enum.map(before, & &1.updated_at)
  end

  test "lost first looks do not put off the ones that follow", ctx do
    for _n <- 1..3, do: lost!(ctx)
    page = page!(ctx.admin)
    window = schedule_window(&deliver/0, 5)

    assert DateTime.to_unix(last_check(page).next_look_at, :microsecond) in window
  end

  test "takes a bounded number a run, and the rest the next", ctx do
    check = lost!(ctx)
    count = SweepWorker.per_org() + 1

    rows =
      for _n <- 1..count do
        check
        |> Map.take([
          :org_id,
          :endpoint_id,
          :target_id,
          :document_type,
          :document_id,
          :event,
          :kind,
          :url,
          :url_template,
          :expected_revision,
          :transitioned_at,
          :next_look_at
        ])
        |> Map.merge(%{state: :stale, acknowledged_at: ago(25, :hour)})
      end

    Ash.Seed.seed!(CMS.ReadbackCheck, rows)
    open = fn -> Enum.count(checks(), &(&1.state == :stale and is_nil(&1.settled_at))) end

    assert open.() == count
    sweep()
    assert open.() == 1
    sweep()
    assert open.() == 0
  end

  test "each site's checks, and one that fails stops neither the others nor the next site",
       ctx do
    other = org("sweep")
    theirs = user(:viewer)

    Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
      organization_id: other.id,
      user_id: theirs.id,
      role: :admin
    })

    target!(endpoint!(theirs, %{}, tenant: other), theirs)
    slug = "theirs-#{System.unique_integer([:positive])}"
    draft = CMS.create_page!(%{title: "T", slug: slug}, actor: theirs, tenant: other)
    CMS.publish_page!(draft, %{}, actor: theirs, tenant: other)
    deliver()
    foreign = Ash.Seed.update!(last_check(draft), %{next_look_at: ago(31, :minute)})
    [job] = jobs(foreign)
    KilnCMS.Repo.delete!(job)

    ours = lost!(ctx)
    broken = untold!(ctx, %{status: :succeeded})

    # A delivery no node can read: telling the check about it raises.
    KilnCMS.Repo.query!(
      "UPDATE webhook_deliveries SET payload = '\"nonsense\"'::jsonb WHERE id = $1",
      [Ecto.UUID.dump!(broken.delivery_id)]
    )

    log = capture_log(&sweep/0)
    assert log =~ "passed over check #{broken.id}"
    assert %{state: :waiting, settled_at: nil} = reload(broken)

    assert [_job] = jobs(ours)
    assert [%{args: %{"org_id" => org_id}}] = jobs(foreign)
    assert org_id == other.id
  end

  defp flush_looks do
    receive do
      {:looked, _conn} -> flush_looks()
    after
      0 -> :ok
    end
  end
end
