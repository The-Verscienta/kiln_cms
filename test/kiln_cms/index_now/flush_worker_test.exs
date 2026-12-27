defmodule KilnCMS.IndexNow.FlushWorkerTest do
  @moduledoc """
  `KilnCMS.IndexNow.FlushWorker` against a stubbed endpoint (#2257): the
  request body, what each answer does to the queue and the status row, the
  backoff that keeps an outage from becoming a retry storm, and the sweep that
  comes back afterwards.
  """
  # async: false — sets the global `KilnCMS.IndexNow` app env and Req.Test stub.
  use KilnCMS.DataCase, async: false

  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.CMS
  alias KilnCMS.CMS.IndexNowPending
  alias KilnCMS.IndexNow
  alias KilnCMS.IndexNow.FlushWorker
  alias KilnCMS.IndexNow.SweepWorker

  @base "http://localhost:4000"

  setup do
    original = Application.get_env(:kiln_cms, IndexNow, [])
    Application.put_env(:kiln_cms, IndexNow, Keyword.put(original, :submit, true))
    on_exit(fn -> Application.put_env(:kiln_cms, IndexNow, original) end)
    :ok
  end

  defp org_id, do: KilnCMS.Accounts.default_org_id()

  defp enable do
    CMS.save_site_index_now!(%{enabled: true}, authorize?: false, tenant: org_id())
  end

  defp settings do
    {:ok, [row]} = CMS.list_site_index_now(authorize?: false, tenant: org_id())
    row
  end

  defp queue(path, queued_at \\ DateTime.utc_now()) do
    Ash.Seed.seed!(IndexNowPending, %{org_id: org_id(), url: path, queued_at: queued_at})
  end

  defp queued do
    [tenant: org_id(), authorize?: false]
    |> CMS.list_index_now_pending!()
    |> Enum.map(& &1.url)
    |> Enum.sort()
  end

  defp flush, do: perform_job(FlushWorker, %{org_id: org_id()})

  defp stub(fun), do: Req.Test.stub(IndexNow, fun)

  defp no_request, do: stub(fn _conn -> flunk("no request expected") end)

  test "POSTs the protocol's JSON body and clears what the engine accepted" do
    row = enable()
    queue(@base <> "/a")
    queue(@base <> "/blog/b")
    test_pid = self()

    stub(fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:request, conn.method, conn.host, conn.request_path, Jason.decode!(body)})
      Plug.Conn.send_resp(conn, 200, "")
    end)

    assert :ok = flush()

    assert_received {:request, "POST", "api.indexnow.org", "/indexnow", body}

    assert body == %{
             "host" => "localhost",
             "key" => row.key,
             "keyLocation" => @base <> "/indexnow.txt",
             "urlList" => [@base <> "/a", @base <> "/blog/b"]
           }

    assert queued() == []

    status = settings()
    assert status.last_outcome == :ok
    assert status.last_http_status == 200
    assert status.last_url_count == 2
    assert status.consecutive_failures == 0
    assert status.next_attempt_after == nil
  end

  test "a URL re-queued while the request is out stays for the next flush" do
    enable()
    queue(@base <> "/a")

    stub(fn conn ->
      # An editor saves the page again while the engine is answering.
      Process.sleep(5)
      CMS.enqueue_index_now_url!(@base <> "/a", actor: IndexNow.system(), tenant: org_id())
      Plug.Conn.send_resp(conn, 200, "")
    end)

    flush()
    assert queued() == [@base <> "/a"]
  end

  test "a flush queued before the deployment stopped submitting sends nothing" do
    enable()
    queue(@base <> "/a")
    Application.put_env(:kiln_cms, IndexNow, submit: false)
    no_request()

    assert :ok = flush()
    assert queued() == [@base <> "/a"]
  end

  test "202 is success too" do
    enable()
    queue(@base <> "/a")
    stub(&Plug.Conn.send_resp(&1, 202, ""))

    flush()
    assert queued() == []
    assert settings().last_outcome == :ok
  end

  test "429 keeps the URLs, honours Retry-After, and the next flush waits it out" do
    enable()
    queue(@base <> "/a")

    stub(fn conn ->
      conn |> Plug.Conn.put_resp_header("retry-after", "120") |> Plug.Conn.send_resp(429, "")
    end)

    before = DateTime.utc_now()
    assert :ok = flush()

    assert queued() == [@base <> "/a"]
    status = settings()
    assert status.last_outcome == :failed
    assert status.last_http_status == 429
    assert status.consecutive_failures == 1
    assert status.last_error =~ "slow down"
    wait = DateTime.diff(status.next_attempt_after, before)
    assert wait >= 119 and wait <= 125

    # A publish during the backoff makes no second request.
    queue(@base <> "/b")
    no_request()
    assert :ok = flush()
    assert queued() == [@base <> "/a", @base <> "/b"]
  end

  test "a 5xx backs off 5 minutes, doubling per consecutive failure" do
    enable()
    queue(@base <> "/a")
    stub(&Plug.Conn.send_resp(&1, 503, ""))

    flush()
    first = settings()
    assert_in_delta DateTime.diff(first.next_attempt_after, DateTime.utc_now()), 300, 5

    # Backoff over: the next flush tries again and doubles the wait.
    CMS.record_index_now_submission!(first, %{next_attempt_after: nil},
      authorize?: false,
      tenant: org_id()
    )

    flush()
    second = settings()
    assert second.consecutive_failures == 2
    assert_in_delta DateTime.diff(second.next_attempt_after, DateTime.utc_now()), 600, 5
    assert queued() == [@base <> "/a"]
  end

  test "a transport error keeps the URLs and records the failure" do
    enable()
    queue(@base <> "/a")
    stub(&Req.Test.transport_error(&1, :econnrefused))

    assert :ok = flush()
    assert queued() == [@base <> "/a"]
    assert settings().last_outcome == :failed
    assert settings().last_http_status == nil
  end

  test "403 (key not verified) keeps the batch: a cached old key file can clear" do
    enable()
    queue(@base <> "/a")
    stub(&Plug.Conn.send_resp(&1, 403, "<html>whatever the engine says</html>"))

    flush()
    assert queued() == [@base <> "/a"]
    status = settings()
    assert status.last_outcome == :failed
    assert status.last_error =~ "verify the key"
    refute status.last_error =~ "whatever the engine says"
    assert status.consecutive_failures == 1
    assert %DateTime{} = status.next_attempt_after
  end

  test "400 drops the batch: the same request cannot succeed" do
    enable()
    queue(@base <> "/a")
    stub(&Plug.Conn.send_resp(&1, 400, ""))

    flush()
    assert queued() == []
    assert settings().last_outcome == :failed
  end

  test "422 drops the batch, which is not in the dropped count (#3986)" do
    enable()
    queue(@base <> "/a")
    queue(@base <> "/b")
    stub(&Plug.Conn.send_resp(&1, 422, ""))

    flush()
    assert queued() == []
    status = settings()
    assert status.last_outcome == :failed
    assert status.last_http_status == 422
    assert status.last_url_count == 2
    assert status.last_dropped_count == 0
  end

  test "a site that turned IndexNow off has its queue dropped, unsent" do
    CMS.save_site_index_now!(%{enabled: false}, authorize?: false, tenant: org_id())
    queue(@base <> "/a")
    no_request()

    assert :ok = flush()
    assert queued() == []
  end

  test "URLs on another host and URLs queued over a week ago are dropped, and counted" do
    enable()
    queue("https://old-domain.example/a")
    queue(@base <> "/stale", DateTime.add(DateTime.utc_now(), -8 * 24 * 3600, :second))
    queue(@base <> "/fresh")
    test_pid = self()

    stub(fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:urls, Jason.decode!(body)["urlList"]})
      Plug.Conn.send_resp(conn, 200, "")
    end)

    flush()
    assert_received {:urls, [@base <> "/fresh"]}
    assert queued() == []
    # The week-old URL and the old host's URL.
    assert settings().last_dropped_count == 2
  end

  test "a URL on another host is counted as dropped however briefly it waited, unsent" do
    enable()
    queue("https://old-domain.example/a")
    no_request()

    assert :ok = flush()
    assert queued() == []
    assert settings().last_dropped_count == 1
  end

  test "at most max_urls go in one request, oldest first; the rest wait" do
    Application.put_env(
      :kiln_cms,
      IndexNow,
      Keyword.put(Application.get_env(:kiln_cms, IndexNow), :max_urls, 2)
    )

    enable()
    now = DateTime.utc_now()
    queue(@base <> "/1", DateTime.add(now, -30, :second))
    queue(@base <> "/2", DateTime.add(now, -20, :second))
    queue(@base <> "/3", DateTime.add(now, -10, :second))
    stub(&Plug.Conn.send_resp(&1, 200, ""))

    flush()
    assert queued() == [@base <> "/3"]
  end

  test "one flush per site at a time, however long the first one has waited" do
    IndexNow.schedule_flush(org_id(), 60)

    # Older than Oban's default 60-second unique period: still absorbs.
    KilnCMS.Repo.update_all(Oban.Job,
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -3600, :second)]
    )

    IndexNow.schedule_flush(org_id(), 0)
    assert [_one] = all_enqueued(worker: FlushWorker)
  end

  describe "SweepWorker" do
    test "queues a flush for a site with URLs waiting, and none for a site backing off" do
      row = enable()
      queue(@base <> "/a")

      assert :ok = perform_job(SweepWorker, %{})
      assert [%{args: %{"org_id" => id}}] = all_enqueued(worker: FlushWorker)
      assert id == org_id()

      KilnCMS.Repo.delete_all(Oban.Job)

      CMS.record_index_now_submission!(
        row,
        %{next_attempt_after: DateTime.add(DateTime.utc_now(), 600, :second)},
        authorize?: false,
        tenant: org_id()
      )

      assert :ok = perform_job(SweepWorker, %{})
      refute_enqueued(worker: FlushWorker)
    end

    test "does nothing on a deployment that does not submit" do
      enable()
      queue(@base <> "/a")
      Application.put_env(:kiln_cms, IndexNow, submit: false)

      assert :ok = perform_job(SweepWorker, %{})
      refute_enqueued(worker: FlushWorker)
    end
  end
end
