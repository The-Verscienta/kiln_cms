defmodule KilnCMS.Backups.ResendRaceTest do
  @moduledoc """
  A re-send's write against retention's marks, under real row locks (#3448).

  `:record_resend` and `:mark_pruned` both lock the row and compute the
  artifacts from it as locked. As in `ReevaluateRaceTest`, these run
  **outside** the sandbox on real connections whose writes commit, and delete
  what they committed on exit; one side holds its transaction open while the
  other is shown to wait. `async: false`: committed rows.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias KilnCMS.Backups
  alias KilnCMS.Backups.Recorder
  alias KilnCMS.Repo

  @moduletag :capture_log

  @stamp "20260801-031700"
  @db "kiln-db-#{@stamp}.dump"
  @a "dest:7f1c3a52-6d1e-4c1b-9a51-2f0e7b6c9d10"
  @b "dest:0b8a7c1e-52a4-4f7e-8f0c-6f8f7a3d2e11"
  @backed_up "2026-08-01T03:17:00Z"

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  setup do
    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(r in "backup_runs", where: r.stamp == @stamp))
        # The report the committed finish enqueues in its transaction (#2229).
        Repo.delete_all(from(j in "oban_jobs", where: j.worker == "KilnCMS.Backups.ReportWorker"))
      end)
    end)
  end

  # A committed run that reached A and not B, on a re-send's chain, and the
  # recorder of that re-send.
  defp begun! do
    unboxed(fn ->
      %{stamp: @stamp, trigger: "test", dir_id: Ash.UUID.generate()}
      |> Backups.start_run!(actor: Backups.system())
      |> Backups.finish_run!(
        %{
          artifacts: [
            %{
              kind: :db,
              name: @db,
              bytes: 100,
              sha256: String.duplicate("a", 64),
              verified: true,
              destinations: %{
                "local" => %{"status" => "ok"},
                @a => %{"status" => "ok", "at" => @backed_up},
                @b => %{"status" => "failed", "at" => @backed_up}
              }
            }
          ],
          destinations: [
            %{key: @a, label: "A", status: :ok},
            %{key: @b, label: "B", status: :failed}
          ],
          offsite_status: :partial
        },
        actor: Backups.system()
      )
      |> Backups.begin_run_resend!(%{chain_id: Ash.UUID.generate()}, actor: Backups.system())
    end)
    |> Recorder.from_begun()
  end

  defp current, do: unboxed(fn -> Backups.get_run_by_stamp!(@stamp, actor: Backups.system()) end)

  # B takes the file.
  defp sent(rec) do
    rec
    |> Recorder.put_destination(@db, @b, :ok)
    |> Recorder.put_run_destination(@b, %{status: :ok, files_ok: 1, files_total: 1})
  end

  # Runs `write` in a transaction that stays open until `release/1`.
  defp hold(write) do
    parent = self()
    task = Task.async(fn -> unboxed(fn -> in_transaction(write, parent) end) end)
    assert_receive {:holding, pid}, 10_000
    {task, pid}
  end

  defp in_transaction(write, parent),
    do: Repo.transaction(fn -> hold_open(write, parent) end)

  defp hold_open(write, parent) do
    result = write.()
    send(parent, {:holding, self()})

    receive do
      :commit -> result
    end
  end

  defp release({task, pid}) do
    send(pid, :commit)
    assert {:ok, result} = Task.await(task, 10_000)
    result
  end

  defp waits(fun) do
    task = Task.async(fn -> unboxed(fun) end)
    # It reached the lock and is waiting on it.
    assert Task.yield(task, 500) == nil
    task
  end

  defp assert_both_landed(run) do
    assert %{status: :succeeded, offsite_status: :complete} = run
    assert [%{destinations: destinations}] = run.artifacts
    assert destinations[@a]["status"] == "pruned"
    assert destinations[@b]["status"] == "ok"
    assert destinations["local"] == %{"status" => "ok"}
  end

  test "retention's mark first: the re-send's write waits, then keeps it" do
    rec = begun!()

    held = hold(fn -> Recorder.mark_pruned([@db], @a) end)
    writing = waits(fn -> rec |> sent() |> Recorder.resend_written() end)
    assert :ok = release(held)
    assert {:ok, rec} = Task.await(writing, 10_000)

    assert_both_landed(current())

    # A re-send writes more than once: the next write keeps it too.
    assert {:ok, _rec} =
             unboxed(fn ->
               rec |> Recorder.log(:info, "resend", "done") |> Recorder.resend_written()
             end)

    assert_both_landed(current())
  end

  test "another chain takes the run while the re-send's write waits: refused, nothing written" do
    rec = begun!()
    other = Ash.UUID.generate()

    held =
      hold(fn ->
        Backups.begin_run_resend!(rec.run, %{chain_id: other}, actor: Backups.system())
      end)

    writing = waits(fn -> rec |> sent() |> Recorder.resend_written() end)
    begun = release(held)
    assert {:error, _rec} = Task.await(writing, 10_000)

    run = current()
    assert %{chain_id: ^other, offsite_status: :partial} = run
    assert run.artifacts == begun.artifacts
    assert run.log == begun.log
  end

  test "the re-send's write first: retention's mark waits, then a later write keeps it" do
    rec = begun!()

    held = hold(fn -> rec |> sent() |> Recorder.resend_written() end)
    pruning = waits(fn -> Recorder.mark_pruned([@db], @a) end)
    assert {:ok, rec} = release(held)
    assert :ok = Task.await(pruning, 10_000)

    assert_both_landed(current())

    # This recorder has never seen the mark.
    assert [%{destinations: %{@a => %{"status" => "ok"}}}] = rec.artifacts

    assert {:ok, _rec} =
             unboxed(fn ->
               rec |> Recorder.log(:info, "resend", "done") |> Recorder.resend_written()
             end)

    assert_both_landed(current())
  end
end
