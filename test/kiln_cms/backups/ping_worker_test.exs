defmodule KilnCMS.Backups.PingWorkerTest do
  @moduledoc """
  A scheduled backup run pings its schedules' dead-man's-switch URL (#2229,
  part B): which outcomes enqueue a ping and of which kind (in the run's own
  transaction, `Run.Changes.EnqueuePings`), and what `PingWorker` sends,
  refuses and records. The URL is a credential: it is never in a job's args
  or errors, a log line (but masked), telemetry or the recorded error.
  """
  use KilnCMS.DataCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import Ecto.Query, only: [from: 2]
  import KilnCMS.Test.BackupSchedules

  alias KilnCMS.Backups
  alias KilnCMS.Backups.PingWorker
  alias KilnCMS.Repo

  @moduletag :capture_log

  @url "https://hc-ping.example.com/0b8e5c4a-secret-token?rid=1"
  @stub KilnCMS.Backups.PingWorker

  defp stamp do
    n = System.unique_integer([:positive])
    "20261128-" <> String.pad_leading(Integer.to_string(rem(n, 1_000_000)), 6, "0")
  end

  defp start!(schedules, attrs \\ %{}) do
    Backups.start_run!(
      Map.merge(
        %{
          stamp: stamp(),
          trigger: "schedule",
          chain_id: Ash.UUID.generate(),
          components: [:db],
          scheduled_components: [:db],
          schedule_ids: Enum.map(schedules, & &1.id)
        },
        attrs
      ),
      actor: Backups.system()
    )
  end

  defp finish!(run, offsite),
    do: Backups.finish_run!(run, %{offsite_status: offsite}, actor: Backups.system())

  defp fail!(run), do: Backups.fail_run!(run, %{error: "tar exited 2"}, actor: Backups.system())

  defp ping_jobs(run_id) do
    Repo.all(
      from(j in Oban.Job,
        where:
          j.worker == "KilnCMS.Backups.PingWorker" and
            fragment("?->>'run_id'", j.args) == ^run_id,
        order_by: j.id
      )
    )
  end

  defp reload(schedule), do: Backups.get_backup_schedule!(schedule.id, actor: Backups.system())

  # Every request the stub answers is sent to the test as `{:pinged, path, query}`.
  defp stub(fun) do
    test = self()

    Req.Test.stub(@stub, fn conn ->
      send(test, {:pinged, conn.request_path, conn.query_string})
      fun.(conn)
    end)
  end

  defp ok_stub, do: stub(&Req.Test.text(&1, "OK"))

  defp run_job(run), do: Enum.map(ping_jobs(run.id), &perform_job(PingWorker, &1.args))

  describe "which outcomes enqueue a ping" do
    test "a fully off-site success: one success job, ids only, available now" do
      s = schedule!(%{ping_url: @url})
      run = s |> List.wrap() |> start!() |> finish!(:complete)

      assert [job] = ping_jobs(run.id)
      assert job.state == "available"
      assert job.queue == "webhooks"
      assert job.max_attempts == 5

      assert job.args == %{
               "schedule_id" => s.id,
               "run_id" => run.id,
               "kind" => "success",
               "finished_at" => DateTime.to_iso8601(run.finished_at)
             }

      refute Jason.encode!(job.args) =~ "hc-ping"
    end

    test "a success with no destination pings success" do
      s = schedule!(%{ping_url: @url})
      run = s |> List.wrap() |> start!() |> finish!(:none)
      assert [%{args: %{"kind" => "success"}}] = ping_jobs(run.id)
    end

    test "a failure and a partly off-site success ping fail" do
      s = schedule!(%{ping_url: @url})

      failed = s |> List.wrap() |> start!() |> fail!()
      assert [%{args: %{"kind" => "fail"}, state: "available"}] = ping_jobs(failed.id)

      partial = s |> List.wrap() |> start!() |> finish!(:partial)
      assert [%{args: %{"kind" => "fail"}}] = ping_jobs(partial.id)
    end

    test "two schedules folded into one run get a job each, in one insert" do
      a = schedule!(%{ping_url: @url})
      b = schedule!(%{ping_url: @url <> "-b", interval: :weekly})
      run = [a, b] |> start!() |> finish!(:complete)

      assert jobs = ping_jobs(run.id)
      assert Enum.map(jobs, & &1.args["schedule_id"]) |> Enum.sort() == Enum.sort([a.id, b.id])
    end

    test "a manual run, a skipped run and a canceled run enqueue nothing" do
      manual = [] |> start!(%{trigger: "manual"}) |> finish!(:complete)
      assert ping_jobs(manual.id) == []

      s = schedule!(%{ping_url: @url})

      skipped =
        Backups.skip_run!(
          %{stamp: stamp(), trigger: "schedule", schedule_ids: [s.id], error: "no pg_dump"},
          actor: Backups.system()
        )

      assert ping_jobs(skipped.id) == []

      running = start!([s], %{chain_id: nil})

      assert {:ok, %{status: :canceled}} =
               Backups.cancel_run(running, actor: platform_admin())

      assert ping_jobs(running.id) == []
    end

    test "a run that failed before sends no success ping when it then succeeds" do
      s = schedule!(%{ping_url: @url})
      run = start!([s])

      {1, _} =
        Repo.update_all(
          from(r in "backup_runs", where: r.id == type(^run.id, :binary_id)),
          set: [last_failed_at: DateTime.utc_now()]
        )

      run = Backups.get_run!(run.id, actor: Backups.system()) |> finish!(:complete)
      assert ping_jobs(run.id) == []
    end

    test "a progress write enqueues nothing" do
      s = schedule!(%{ping_url: @url})
      run = start!([s])
      Backups.record_run_progress!(run, %{offsite_status: :complete}, actor: Backups.system())
      assert ping_jobs(run.id) == []
    end

    test "a finish that rolls back leaves no job" do
      s = schedule!(%{ping_url: @url})
      run = start!([s])

      assert {:error, :rolled_back} =
               Repo.transaction(fn ->
                 finish!(run, :complete)
                 assert [_job] = ping_jobs(run.id)
                 Repo.rollback(:rolled_back)
               end)

      assert ping_jobs(run.id) == []
    end
  end

  describe "a ping that goes out" do
    test "a success requests the URL as stored and records it" do
      ok_stub()
      s = schedule!(%{ping_url: @url})
      run = [s] |> start!() |> finish!(:complete)

      assert [:ok] = run_job(run)
      assert_received {:pinged, "/0b8e5c4a-secret-token", "rid=1"}

      assert %{last_ping_kind: :success, last_ping_error: nil, last_ping_at: %DateTime{}} =
               s = reload(s)

      assert DateTime.compare(s.last_ping_run_finished_at, run.finished_at) == :eq
    end

    test "a failure requests <url>/fail, the query kept" do
      ok_stub()
      s = schedule!(%{ping_url: @url})
      run = [s] |> start!() |> fail!()

      assert [:ok] = run_job(run)
      assert_received {:pinged, "/0b8e5c4a-secret-token/fail", "rid=1"}
      assert %{last_ping_kind: :fail, last_ping_error: nil} = reload(s)
    end

    test "the fail URL joins the path" do
      assert PingWorker.ping_url("https://hc.example.com/x", "fail") ==
               "https://hc.example.com/x/fail"

      assert PingWorker.ping_url("https://hc.example.com/x/?a=b", "fail") ==
               "https://hc.example.com/x/fail?a=b"

      assert PingWorker.ping_url("https://hc.example.com", "fail") ==
               "https://hc.example.com/fail"

      assert PingWorker.ping_url("https://hc.example.com/x", "success") ==
               "https://hc.example.com/x"
    end

    test "a 200 with a large body counts as success, and the body is never stored" do
      stub(&Req.Test.text(&1, String.duplicate("body-text ", 410)))
      s = schedule!(%{ping_url: @url})
      run = [s] |> start!() |> finish!(:complete)

      assert [:ok] = run_job(run)
      s = reload(s)
      assert s.last_ping_kind == :success
      refute inspect(Map.from_struct(s)) =~ "body-text"
    end

    test "a 4xx is recorded and not retried" do
      stub(&(&1 |> Plug.Conn.put_status(404) |> Req.Test.text("no such check secret")))
      s = schedule!(%{ping_url: @url})
      run = [s] |> start!() |> finish!(:complete)

      assert [:ok] = run_job(run)
      assert %{last_ping_error: "answered HTTP 404", last_ping_at: nil} = reload(s)
    end

    test "a 5xx is recorded and retried, with a fixed reason" do
      stub(&(&1 |> Plug.Conn.put_status(503) |> Req.Test.text("down")))
      s = schedule!(%{ping_url: @url})
      run = [s] |> start!() |> finish!(:complete)

      assert [{:error, :http_5xx}] = run_job(run)
      assert %{last_ping_error: "answered HTTP 503"} = reload(s)
    end

    test "a timeout retries, and the job's stored error names no URL" do
      stub(&Req.Test.transport_error(&1, :timeout))
      s = schedule!(%{ping_url: @url})
      run = [s] |> start!() |> finish!(:complete)

      Oban.drain_queue(queue: :webhooks)

      assert [job] = ping_jobs(run.id)
      assert job.state == "retryable"
      assert [%{"error" => error}] = job.errors
      assert error =~ ":timeout"
      refute error =~ "hc-ping"
      refute error =~ "secret-token"
      assert %{last_ping_error: "timed out"} = reload(s)
    end

    test "a redirect is not followed, even to an allowed host" do
      stub(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "http://127.0.0.1/internal")
        |> Plug.Conn.send_resp(302, "")
      end)

      s = schedule!(%{ping_url: @url})
      run = [s] |> start!() |> finish!(:complete)

      assert [:ok] = run_job(run)
      assert_received {:pinged, "/0b8e5c4a-secret-token", _query}
      refute_received {:pinged, "/internal", _query}

      assert %{last_ping_error: "answered with a redirect (HTTP 302), which isn't followed"} =
               reload(s)
    end
  end

  describe "a URL that is refused by the time it runs" do
    test "no request is made, Kiln's sentence is recorded, and only the masked URL is logged" do
      ok_stub()
      s = schedule!(%{}) |> force!(ping_url: "http://10.0.0.5/0b8e5c4a-secret-token")
      run = [s] |> start!() |> finish!(:complete)

      log = capture_log([level: :warning], fn -> assert [:ok] = run_job(run) end)

      refute_received {:pinged, _path, _query}

      assert %{
               last_ping_error: "refused: the URL must not target private or link-local addresses"
             } =
               reload(s)

      assert log =~ "http://10.0.0.5"
      refute log =~ "secret-token"
    end
  end

  describe "what is sent when it runs" do
    test "nothing for a schedule that is gone or has no URL now" do
      ok_stub()
      admin = platform_admin()
      a = schedule!(%{ping_url: @url}, admin)
      b = schedule!(%{ping_url: @url, interval: :weekly}, admin)
      run = [a, b] |> start!() |> finish!(:complete)

      Backups.destroy_backup_schedule!(a, actor: admin)
      Backups.update_backup_schedule!(b, %{ping_url: nil}, actor: admin)

      assert [:ok, :ok] = run_job(run)
      refute_received {:pinged, _path, _query}
    end

    test "nothing for a run that didn't cover every component of the schedule" do
      ok_stub()
      s = schedule!(%{ping_url: @url}) |> force!(components: ["db", "media"])

      success = [s] |> start!() |> finish!(:complete)
      failure = [s] |> start!() |> fail!()

      assert [:ok] = run_job(success)
      assert [:ok] = run_job(failure)
      refute_received {:pinged, _path, _query}
      assert %{last_ping_at: nil, last_ping_error: nil} = reload(s)
    end

    test "no success for a run that no longer has that outcome" do
      ok_stub()
      s = schedule!(%{ping_url: @url})
      run = [s] |> start!() |> finish!(:complete)

      {1, _} =
        Repo.update_all(
          from(r in "backup_runs", where: r.id == type(^run.id, :binary_id)),
          set: [offsite_status: "partial"]
        )

      assert [:ok] = run_job(run)
      refute_received {:pinged, _path, _query}
    end

    test "nothing when a newer run's ping is already recorded" do
      ok_stub()
      s = schedule!(%{ping_url: @url})
      old = [s] |> start!() |> fail!()
      new = [s] |> start!() |> finish!(:complete)

      assert [:ok] = run_job(new)
      assert_received {:pinged, "/0b8e5c4a-secret-token", _query}

      assert [:ok] = run_job(old)
      refute_received {:pinged, _path, _query}
      assert %{last_ping_kind: :success} = reload(s)
    end

    test "a late /fail is not sent once a newer run has claimed the check" do
      ok_stub()
      s = schedule!(%{ping_url: @url})
      old = [s] |> start!() |> fail!()

      # A newer run's job claimed the check (its request may still be in
      # flight): the older job's claim matches no row.
      Backups.record_backup_schedule_ping!(
        s,
        %{run_finished_at: DateTime.add(old.finished_at, 60, :second)},
        actor: Backups.system()
      )

      assert [:ok] = run_job(old)
      refute_received {:pinged, _path, _query}
      assert %{last_ping_at: nil, last_ping_error: nil} = reload(s)
    end

    test "an outcome the guard refuses after the request is dropped, not retried" do
      s = schedule!(%{ping_url: @url})
      run = [s] |> start!() |> fail!()
      newer = DateTime.add(run.finished_at, 60, :second)

      # A newer run claims the check while this job's request is in flight.
      stub(fn conn ->
        {:ok, id} = Ecto.UUID.dump(s.id)

        {1, _} =
          Repo.update_all(from(x in "backup_schedules", where: x.id == ^id),
            set: [last_ping_run_finished_at: newer]
          )

        Req.Test.text(conn, "OK")
      end)

      log = capture_log([level: :warning], fn -> assert [:ok] = run_job(run) end)

      assert_received {:pinged, "/0b8e5c4a-secret-token/fail", _query}
      # capture_log also sees warnings from other async backup tests (#3860).
      refute log =~ "Backup ping of schedule #{s.id} not recorded"
      s = reload(s)
      assert %{last_ping_at: nil, last_ping_kind: nil} = s
      assert DateTime.compare(s.last_ping_run_finished_at, newer) == :eq
    end

    test "telemetry names the schedule and the kind, never the URL" do
      stub(&(&1 |> Plug.Conn.put_status(404) |> Req.Test.text("")))
      test = self()
      ref = make_ref()

      :telemetry.attach_many(
        "ping-#{inspect(ref)}",
        [[:kiln_cms, :backups, :ping, :sent], [:kiln_cms, :backups, :ping, :failed]],
        fn event, measurements, metadata, _config ->
          send(test, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach("ping-#{inspect(ref)}") end)

      s = schedule!(%{ping_url: @url})
      run = [s] |> start!() |> finish!(:complete)
      assert [:ok] = run_job(run)

      assert_received {:telemetry, [:kiln_cms, :backups, :ping, :failed], %{count: 1}, metadata}
      assert metadata.schedule_id == s.id
      assert metadata.kind == "success"
      refute inspect(metadata) =~ "hc-ping"
    end
  end
end
