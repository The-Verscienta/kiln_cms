defmodule KilnCMS.CMS.ContentReleaseUnknownStateTest do
  @moduledoc """
  A content release in a state a newer release wrote (#3508, part C): it loads,
  and nothing schedules, ships, rolls back, archives or deletes it.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Checks.LiveOrScheduled
  alias KilnCMS.CMS.ContentRelease
  alias KilnCMS.CMS.Releases
  alias KilnCMS.CMS.Workers.ReleaseWorker
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Types.UnknownAtom

  @moduletag :capture_log
  @table "content_releases"

  setup do
    admin = user(:admin)
    n = uniq()
    page = CMS.create_page!(%{title: "Held #{n}", slug: "held-#{n}"}, actor: admin)
    release = CMS.create_release!(%{name: "Launch #{n}"}, actor: admin)

    item =
      CMS.add_release_item!(
        %{release_id: release.id, content_type: "page", content_id: page.id, action: :publish},
        actor: admin
      )

    past = DateTime.add(DateTime.utc_now(), -60)
    release = CMS.schedule_release!(release, %{scheduled_at: past}, actor: admin)
    NewerReleaseRows.triggered_column!(@table, release.id, "state")

    %{
      admin: admin,
      page: page,
      item: item,
      release: load!(release),
      org: Accounts.default_org_id()
    }
  end

  defp uniq, do: System.unique_integer([:positive])

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "unknown-release-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp load!(release), do: CMS.get_release!(release.id, authorize?: false)
  defp stored(release), do: NewerReleaseRows.stored_row(@table, release.id)

  defp assert_nothing_moved(ctx, before) do
    assert stored(ctx.release) == before
    assert CMS.get_page!(ctx.page.id, authorize?: false).state == :draft
    assert CMS.get_release_item!(ctx.item.id, authorize?: false).status == :pending
  end

  test "loads as the stored text", ctx do
    assert ctx.release.state == %UnknownAtom{value: NewerReleaseRows.unknown()}
    refute ctx.release.id in Enum.map(CMS.list_editable_releases!(actor: ctx.admin), & &1.id)

    assert ctx.release.id in Enum.map(
             CMS.list_releases_in_unknown_state!(actor: ctx.admin),
             & &1.id
           )
  end

  test "the state lists cover every state the machine has" do
    all = Enum.sort(AshStateMachine.Info.state_machine_all_states(ContentRelease))
    assert Enum.sort(ContentRelease.states()) == all

    assert Enum.sort(ContentRelease.going_live_states() ++ ContentRelease.not_going_live_states()) ==
             all
  end

  test "the go-live trigger never picks it up, though it is due", ctx do
    before = stored(ctx.release)

    assert %{failure: 0, discard: 0} =
             AshOban.schedule_and_run_triggers({ContentRelease, :go_live},
               drain_queues?: true,
               with_recursion: true,
               with_scheduled: true
             )

    assert_nothing_moved(ctx, before)
  end

  test "no transition, archive or delete moves it, even from a stale struct", ctx do
    before = stored(ctx.release)
    admin = [actor: ctx.admin]
    system = [actor: CMS.Housekeeping.system(:releases), tenant: ctx.org]
    later = %{scheduled_at: DateTime.add(DateTime.utc_now(), 3600)}

    calls = [
      {:scheduled, &CMS.schedule_release(&1, later, admin)},
      {:scheduled, &CMS.unschedule_release(&1, %{}, admin)},
      {:scheduled, &CMS.start_release(&1, %{}, admin)},
      {:published, &CMS.start_release_rollback(&1, %{}, admin)},
      {:publishing, &CMS.abandon_release(&1, %{}, admin)},
      {:failed, &CMS.reopen_release(&1, %{}, admin)},
      {:open, &CMS.archive_release(&1, %{}, admin)},
      {:open, &CMS.destroy_release(&1, admin)},
      {:publishing, &CMS.mark_release_published(&1, %{}, system)},
      {:publishing, &CMS.mark_release_failed(&1, %{}, system)},
      {:rolling_back, &CMS.mark_release_rolled_back(&1, %{}, system)},
      {:rolling_back, &CMS.mark_release_rollback_failed(&1, %{}, system)}
    ]

    for {known, call} <- calls, struct <- [ctx.release, %{ctx.release | state: known}] do
      assert {:error, %Ash.Error.Invalid{}} = call.(struct)
    end

    for opts <- [[actor: user(:editor)]] do
      assert {:error, _} = CMS.archive_release(ctx.release, %{}, opts)
      assert {:error, _} = CMS.destroy_release(ctx.release, opts)
    end

    assert_nothing_moved(ctx, before)
  end

  test "neither the go-live nor the rollback runs, and the job waits, then fails", ctx do
    before = stored(ctx.release)
    assert {:error, {:unexpected_state, _}} = Releases.publish(ctx.release)
    assert {:error, {:unexpected_state, _}} = Releases.roll_back(ctx.release)

    for mode <- ~w(publish rollback) do
      job = %{"release_id" => ctx.release.id, "org_id" => ctx.org, "mode" => mode}
      now = DateTime.utc_now()
      assert {:snooze, _} = ReleaseWorker.perform(%Oban.Job{args: job, inserted_at: now})

      log =
        capture_log(fn ->
          old = DateTime.add(now, -3600)
          assert {:error, _} = ReleaseWorker.perform(%Oban.Job{args: job, inserted_at: old})
        end)

      assert log =~ NewerReleaseRows.unknown()
    end

    assert_nothing_moved(ctx, before)
  end

  test "its items can't be edited, still hold their record, and count as going live", ctx do
    admin = [actor: ctx.admin]
    before = stored(ctx.release)

    assert {:error, _} = CMS.cancel_release_item(ctx.item, %{}, admin)
    assert {:error, _} = CMS.set_release_item_action(ctx.item, %{action: :unpublish}, admin)

    other = CMS.create_release!(%{name: "Other"}, admin)

    assert {:error, _} =
             CMS.add_release_item(
               %{
                 release_id: other.id,
                 content_type: "page",
                 content_id: ctx.page.id,
                 action: :publish
               },
               admin
             )

    # What refuses an `/mcp` edit of the record.
    assert LiveOrScheduled.live_scheduled_or_released?(ctx.page, ctx.org)
    assert %{cancelled: 0, failed: 0} = CMS.StrandedReleaseItemSweep.run()
    assert_nothing_moved(ctx, before)
  end

  test "only scheduled, publishing and unknown count as going live", ctx do
    for state <- ContentRelease.states() do
      NewerReleaseRows.triggered_column!(@table, ctx.release.id, "state", to_string(state))

      assert LiveOrScheduled.live_scheduled_or_released?(ctx.page, ctx.org) ==
               state in [:scheduled, :publishing],
             "state #{state}"
    end
  end
end
