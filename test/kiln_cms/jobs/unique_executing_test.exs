defmodule KilnCMS.Jobs.UniqueExecutingTest do
  @moduledoc """
  Workers that read the live row when they run must not dedupe a new job
  against one that is already executing (#3360). The running job read the row
  before the change that enqueued the new one, so collapsing the two drops
  that change until the next enqueue. A job that has not started still
  absorbs a duplicate: it reads the row when it runs.

  The queued job must not then run beside the running one
  (`KilnCMS.Jobs.OneAtATime`): it snoozes until that one is done, and while it
  waits in `:scheduled` it absorbs every further enqueue. A read miss, which
  carries no change, is absorbed by a running fire.
  """
  use KilnCMS.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.Firing.FireWorker
  alias KilnCMS.I18n.{RefireInheritingWorker, SharedFieldsWorker}
  alias KilnCMS.Jobs.OneAtATime
  alias KilnCMS.OEmbed.ResolveWorker

  alias KilnCMS.Search.{
    BlockEmbeddingWorker,
    EmbeddingWorker,
    MeilisearchWorker,
    TagEmbeddingWorker
  }

  defp org, do: KilnCMS.Accounts.default_org_id()

  defp move_to(job, state, attempted_ago \\ 10)

  defp move_to(%Oban.Job{id: id}, "executing", attempted_ago) do
    started = DateTime.add(DateTime.utc_now(), -attempted_ago)

    {1, _} =
      from(j in Oban.Job, where: j.id == ^id)
      |> KilnCMS.Repo.update_all(set: [state: "executing", attempted_at: started, attempt: 1])
  end

  defp move_to(%Oban.Job{id: id}, state, _attempted_ago) do
    {1, _} =
      from(j in Oban.Job, where: j.id == ^id)
      |> KilnCMS.Repo.update_all(
        set: [state: state, scheduled_at: DateTime.add(DateTime.utc_now(), -1)]
      )
  end

  defp reload(%Oban.Job{id: id}), do: KilnCMS.Repo.get!(Oban.Job, id)

  defp insert(worker, args, opts \\ []), do: args |> worker.new(opts) |> Oban.insert!()

  defp fire_args, do: %{"org_id" => org(), "type" => "page", "id" => Ecto.UUID.generate()}

  # One `{worker, args}` per worker whose `perform/1` reads the live row.
  defp workers do
    id = Ecto.UUID.generate()

    [
      {FireWorker, %{"org_id" => org(), "type" => "page", "id" => id}},
      {MeilisearchWorker, %{"org_id" => org(), "op" => "upsert", "type" => "page", "id" => id}},
      {EmbeddingWorker,
       %{"org_id" => org(), "resource" => "Elixir.KilnCMS.CMS.Page", "id" => id}},
      {BlockEmbeddingWorker, %{"org_id" => org(), "type" => "page", "id" => id}},
      {TagEmbeddingWorker, %{"org_id" => org(), "tag_id" => id}},
      {SharedFieldsWorker, %{"org_id" => org(), "type" => "page", "id" => id}},
      {RefireInheritingWorker, %{"org_id" => org()}},
      {ResolveWorker, %{"org_id" => org(), "resource" => "Elixir.KilnCMS.CMS.Page", "id" => id}}
    ]
  end

  describe "enqueueing" do
    test "a job enqueued while the same one executes is queued, not dropped" do
      for {worker, args} <- workers() do
        running = insert(worker, args)
        move_to(running, "executing")

        queued = insert(worker, args)

        refute queued.conflict?, "#{inspect(worker)} dropped a job behind an executing one"
        assert queued.id != running.id
      end
    end

    test "a job that has not started still absorbs a duplicate" do
      for {worker, args} <- workers(), state <- ~w(available scheduled retryable) do
        waiting = insert(worker, args)
        move_to(waiting, state)

        duplicate = insert(worker, args)

        assert duplicate.conflict?, "#{inspect(worker)} did not dedupe against #{state}"
        assert duplicate.id == waiting.id

        # Clear it so the next state starts from nothing pending.
        move_to(waiting, "completed")
      end
    end
  end

  describe "one at a time per key" do
    test "every changed worker waits for an older job with its key" do
      for {worker, args} <- workers() do
        running = insert(worker, args)
        move_to(running, "executing", 10)
        queued = insert(worker, args)
        move_to(queued, "executing", 1)

        assert {:snooze, _seconds} = OneAtATime.wait_turn(worker, reload(queued)),
               "#{inspect(worker)} ran beside an older job with its key"

        assert :ok = OneAtATime.wait_turn(worker, reload(running))

        move_to(running, "completed")
        move_to(queued, "completed")
      end
    end

    test "a job behind a running one snoozes without using an attempt, then absorbs enqueues" do
      args = fire_args()
      running = insert(FireWorker, args)
      move_to(running, "executing")
      queued = insert(FireWorker, args)

      assert %{snoozed: 1, success: 0} = Oban.drain_queue(queue: :firing)

      waiting = reload(queued)
      assert waiting.state == "scheduled"
      assert waiting.attempt == 0

      # A third enqueue, after the queued job started and stepped back.
      third = insert(FireWorker, args)
      assert third.conflict?
      assert third.id == queued.id
    end

    test "the waiting job runs once the older one is done" do
      args = fire_args()
      running = insert(FireWorker, args)
      move_to(running, "executing")
      queued = insert(FireWorker, args)
      assert %{snoozed: 1} = Oban.drain_queue(queue: :firing)

      move_to(running, "completed")
      move_to(queued, "scheduled")

      # No published page has that id, so the fire runs and cancels itself.
      assert %{snoozed: 0, cancelled: 1} =
               Oban.drain_queue(queue: :firing, with_scheduled: true)

      assert reload(queued).state == "cancelled"
    end

    test "a job with another key is not held up" do
      running = insert(FireWorker, fire_args())
      move_to(running, "executing")
      other = insert(FireWorker, fire_args())
      move_to(other, "executing", 1)

      assert :ok = OneAtATime.wait_turn(FireWorker, reload(other))
    end

    test "of two that started together, the lower id runs and the other waits" do
      args = fire_args()
      first = insert(FireWorker, args)
      move_to(first, "executing", 5)
      second = insert(FireWorker, args)

      # The same `attempted_at` on both.
      started = reload(first).attempted_at

      from(j in Oban.Job, where: j.id == ^second.id)
      |> KilnCMS.Repo.update_all(set: [state: "executing", attempted_at: started])

      assert :ok = OneAtATime.wait_turn(FireWorker, reload(first))
      assert {:snooze, _} = OneAtATime.wait_turn(FireWorker, reload(second))
    end

    test "a retry of an older job waits for a newer one already running" do
      args = fire_args()
      older = insert(FireWorker, args)
      move_to(older, "executing", 1)
      newer = insert(FireWorker, args)
      refute newer.conflict?
      move_to(newer, "executing", 10)

      assert {:snooze, _} = OneAtATime.wait_turn(FireWorker, reload(older))
    end

    test "a waiting job inserted more than a minute ago still absorbs enqueues" do
      for {worker, args} <- workers() do
        running = insert(worker, args)
        move_to(running, "executing", 120)
        waiting = insert(worker, args)
        move_to(waiting, "scheduled")

        from(j in Oban.Job, where: j.id == ^waiting.id)
        |> KilnCMS.Repo.update_all(set: [inserted_at: DateTime.add(DateTime.utc_now(), -3600)])

        duplicate = insert(worker, args)

        assert duplicate.conflict?,
               "#{inspect(worker)} stopped absorbing behind a job waiting an hour"

        assert duplicate.id == waiting.id

        move_to(running, "completed")
        move_to(waiting, "completed")
      end
    end

    test "a blocker executing past the orphan bound does not hold the key" do
      for {worker, args} <- workers() do
        orphan = insert(worker, args)
        # No changed worker sets a timeout, so the bound is 15 minutes.
        move_to(orphan, "executing", 16 * 60)
        queued = insert(worker, args)
        move_to(queued, "executing", 1)

        assert :ok = OneAtATime.wait_turn(worker, reload(queued)),
               "#{inspect(worker)} waited for an orphan"

        move_to(orphan, "completed")
        move_to(queued, "completed")
      end
    end

    test "a blocker inside a worker's own timeout still holds the key" do
      args = fire_args()
      running = insert(FireWorker, args)
      move_to(running, "executing", 14 * 60)
      queued = insert(FireWorker, args)
      move_to(queued, "executing", 1)

      assert {:snooze, _} = OneAtATime.wait_turn(FireWorker, reload(queued))
    end

    test "a worker without unique keys is refused" do
      assert_raise ArgumentError, ~r/no unique :keys/, fn ->
        OneAtATime.wait_turn(KilnCMS.Firing.StaticExportWorker, %Oban.Job{args: %{}})
      end
    end

    test "a Meilisearch reindex does not wait for a running one" do
      args = %{"org_id" => org(), "op" => "reindex"}
      running = args |> MeilisearchWorker.new() |> Oban.insert!()
      move_to(running, "executing")
      queued = MeilisearchWorker.enqueue_reindex(org()) |> elem(1)
      refute queued.conflict?
      move_to(queued, "executing", 1)

      refute match?({:snooze, _}, MeilisearchWorker.perform(reload(queued)))
    end

    test "a job that was never inserted runs" do
      assert :ok = OneAtATime.wait_turn(FireWorker, %Oban.Job{args: fire_args()})
    end
  end

  describe "read misses" do
    test "a read miss behind a running fire queues nothing" do
      args = fire_args()
      running = insert(FireWorker, args)
      move_to(running, "executing")

      miss = insert(FireWorker, args, unique: FireWorker.read_miss_unique())

      assert miss.conflict?
      assert miss.id == running.id
    end

    test "enqueue_backfill/2 skips a document whose fire is running" do
      %{"id" => id} = args = fire_args()
      running = insert(FireWorker, args)
      move_to(running, "executing")

      assert FireWorker.enqueue_backfill([{org(), :page, id}]) == 0
    end

    test "enqueue_backfill/2 with a change queues behind a running fire" do
      %{"id" => id} = args = fire_args()
      running = insert(FireWorker, args)
      move_to(running, "executing")

      assert FireWorker.enqueue_backfill([{org(), :page, id}], change: true) == 1
      assert FireWorker.enqueue_backfill([{org(), :page, id}], change: true) == 0
    end

    test "enqueue_backfill/2 skips a document whose fire has not started" do
      %{"id" => id} = args = fire_args()
      insert(FireWorker, args)

      assert FireWorker.enqueue_backfill([{org(), :page, id}]) == 0
      assert FireWorker.enqueue_backfill([{org(), :page, id}], change: true) == 0
    end
  end
end
