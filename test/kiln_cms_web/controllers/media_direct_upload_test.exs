defmodule KilnCMSWeb.MediaDirectUploadTest do
  @moduledoc """
  The presigned direct-upload flow (`KilnCMS.Media.DirectUpload`), end to end
  on the S3 adapter against an in-memory bucket behind the adapter's
  `Req.Test` seam — so the presigning, the ranged reads of the staged object,
  the ingest's public `PUT` and the staging delete are all real ExAws requests.

  `async: false`: it swaps the global storage adapter to S3 and configures a
  private bucket, and the claim tests (#2724) shorten the claim's lease and
  heartbeat in the application env.
  """
  use KilnCMSWeb.ConnCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Media.{StagedUploadClaim, StagedUploadCleanup}

  # The refusal paths log what they refused (Ingest, the cleanup worker).
  @moduletag :capture_log

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
       )

  @private_bucket "kiln-test-private"

  setup do
    storage = Application.get_env(:kiln_cms, KilnCMS.Storage)
    s3 = Application.get_env(:kiln_cms, KilnCMS.Storage.S3)

    Application.put_env(:kiln_cms, KilnCMS.Storage, adapter: KilnCMS.Storage.S3)
    Application.put_env(:kiln_cms, KilnCMS.Storage.S3, [private_bucket: @private_bucket] ++ s3)

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Storage, storage)
      Application.put_env(:kiln_cms, KilnCMS.Storage.S3, s3)
    end)

    {:ok, bucket} = Agent.start_link(fn -> %{} end)
    {:ok, hooks} = Agent.start_link(fn -> [] end)
    fake_s3(bucket, hooks)

    editor = user(:editor)
    %{bucket: bucket, hooks: hooks, editor: editor, key: mint(editor, :read_write)}
  end

  # A bucket in an Agent: PUT stores, ranged GET answers 206 with the
  # Content-Range the adapter reads the total from, DELETE removes. Paths are
  # `/<bucket>/<key>` (path-style addressing, the adapter's default).
  defp fake_s3(bucket, hooks) do
    Req.Test.stub(KilnCMS.Storage.S3, &s3_request(&1, bucket, hooks))
  end

  defp s3_request(%{method: "GET"} = conn, bucket, hooks) do
    # A hook registered with `during_copy/2` runs once, on the first read of
    # the copy (not the one-byte size probe before it), and before the object
    # is looked up — what happens to it in the hook is what the copy sees.
    unless Plug.Conn.get_req_header(conn, "range") == ["bytes=0-0"], do: run_hook(hooks)
    s3_request(conn, bucket)
  end

  defp s3_request(conn, bucket, _hooks), do: s3_request(conn, bucket)

  defp run_hook(hooks) do
    case Agent.get_and_update(hooks, fn hooks -> {hooks, []} end) do
      [hook] -> hook.()
      [] -> :ok
    end
  end

  defp s3_request(%{method: "PUT", request_path: path} = conn, bucket) do
    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 100_000_000)
    Agent.update(bucket, &Map.put(&1, path, body))
    Plug.Conn.send_resp(conn, 200, "")
  end

  defp s3_request(%{method: "DELETE", request_path: path} = conn, bucket) do
    Agent.update(bucket, &Map.delete(&1, path))
    Plug.Conn.send_resp(conn, 204, "")
  end

  defp s3_request(%{method: "GET", request_path: path} = conn, bucket) do
    case Agent.get(bucket, &Map.get(&1, path)) do
      nil -> Plug.Conn.send_resp(conn, 404, "")
      bytes -> ranged(conn, bytes)
    end
  end

  defp ranged(conn, bytes) do
    total = byte_size(bytes)
    [range] = Plug.Conn.get_req_header(conn, "range")
    [first, last] = Regex.run(~r/bytes=(\d+)-(\d*)/, range, capture: :all_but_first)
    first = String.to_integer(first)
    last = if last == "", do: total - 1, else: min(String.to_integer(last), total - 1)

    conn
    |> Plug.Conn.put_resp_header("content-range", "bytes #{first}-#{last}/#{total}")
    |> Plug.Conn.send_resp(206, binary_part(bytes, first, last - first + 1))
  end

  defp put_object(bucket, path, bytes), do: Agent.update(bucket, &Map.put(&1, path, bytes))
  defp objects(bucket), do: Agent.get(bucket, & &1)

  defp during_copy(ctx, hook), do: Agent.update(ctx.hooks, fn _ -> [hook] end)

  defp staging_key(path), do: String.replace_prefix(path, "/#{@private_bucket}/", "")

  # The upload's cleanup job, as Oban holds it.
  defp cleanup_job(path) do
    worker = Oban.Worker.to_string(StagedUploadCleanup)
    key = staging_key(path)

    KilnCMS.Repo.one!(
      from j in Oban.Job,
        where: j.worker == ^worker and fragment("? @> ?", j.args, ^%{"key" => key})
    )
  end

  defp set_scheduled_at(path, at) do
    from(j in Oban.Job, where: j.id == ^cleanup_job(path).id)
    |> KilnCMS.Repo.update_all(set: [scheduled_at: at])
  end

  # What Oban's stager and a producer would do at `at`: run every `media` job
  # that is due by then.
  defp run_due_media_jobs(at \\ DateTime.utc_now()),
    do: Oban.drain_queue(queue: :media, with_scheduled: at)

  defp complete(ctx, token, extra \\ %{}),
    do:
      post_json(
        build_conn(),
        ctx.key,
        "/api/media/uploads/complete",
        Map.put(extra, :token, token)
      )

  defp error_code(conn, status),
    do: json_response(conn, status)["errors"] |> hd() |> Map.fetch!("code")

  defp media_count(ctx), do: length(CMS.list_media_items!(actor: ctx.editor))

  # `lease_ms` is read on every claim and renewal, `heartbeat_ms` when a
  # completion's heartbeat starts; the module is `async: false`, so a test
  # that sets them sets them for its own completions only. A lease must be
  # longer than the claim's five-second stager margin, or its first renewal
  # finds it lost.
  defp short_lease(lease_ms, heartbeat_ms) do
    previous = Application.get_env(:kiln_cms, StagedUploadClaim)

    Application.put_env(:kiln_cms, StagedUploadClaim,
      lease_ms: lease_ms,
      heartbeat_ms: heartbeat_ms
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:kiln_cms, StagedUploadClaim, previous),
        else: Application.delete_env(:kiln_cms, StagedUploadClaim)
    end)
  end

  # ExAws's own retry of a 5xx sleeps up to seconds between its ten attempts.
  # The env is read per request, and the module is `async: false`.
  defp fast_ex_aws_retries do
    original = Application.get_env(:ex_aws, :retries)

    on_exit(fn ->
      if original,
        do: Application.put_env(:ex_aws, :retries, original),
        else: Application.delete_env(:ex_aws, :retries)
    end)

    Application.put_env(:ex_aws, :retries,
      max_attempts: 2,
      base_backoff_in_ms: 1,
      max_backoff_in_ms: 1
    )
  end

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "direct-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp mint(owner, access) do
    owner.id
    |> Accounts.mint_api_key!(
      "direct",
      DateTime.add(DateTime.utc_now(), 30, :day),
      %{access: access},
      actor: user(:admin)
    )
    |> Ash.Resource.get_metadata(:plaintext_api_key)
  end

  defp post_json(conn, key, path, body) do
    conn
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end

  # Issue an upload for `bytes`, and return the token plus the fake bucket
  # path the presigned URL points at — what a client's PUT would write.
  defp begin(ctx, bytes, filename \\ "clip.png") do
    data =
      ctx.conn
      |> post_json(ctx.key, "/api/media/uploads", %{
        filename: filename,
        byte_size: byte_size(bytes)
      })
      |> json_response(201)
      |> Map.fetch!("data")

    %{data: data, path: URI.parse(data["upload_url"]).path}
  end

  test "begin issues a presigned PUT into the private bucket, size-locked", ctx do
    %{data: data, path: path} = begin(ctx, @png)

    assert data["method"] == "PUT"
    assert path =~ ~r"^/#{@private_bucket}/direct-uploads/[0-9a-f-]{36}$"
    assert data["headers"] == %{"content-length" => Integer.to_string(byte_size(@png))}

    query = URI.decode_query(URI.parse(data["upload_url"]).query)
    assert query["X-Amz-SignedHeaders"] == "content-length;host"
    assert query["X-Amz-Expires"] == Integer.to_string(KilnCMS.Media.DirectUpload.url_ttl())
    assert is_binary(data["token"])

    # The staging object is cleaned up even if the client never completes.
    "/#{@private_bucket}/" <> key = path

    assert_enqueued(worker: KilnCMS.Media.StagedUploadCleanup, args: %{key: key})
  end

  test "complete runs the staged bytes through the pipeline and removes the staging object",
       ctx do
    %{data: data, path: path} = begin(ctx, @png, "from-s3.txt")
    put_object(ctx.bucket, path, @png)

    conn =
      post_json(build_conn(), ctx.key, "/api/media/uploads/complete", %{
        token: data["token"],
        alt: "Direct",
        focal_x: 0.2
      })

    attrs = json_response(conn, 201)["data"]["attributes"]
    # Sniffed from the bytes, not the declared name.
    assert attrs["content_type"] == "image/png"
    assert attrs["alt"] == "Direct"
    assert attrs["focal_x"] == 0.2
    assert attrs["uploaded_by_id"] == ctx.editor.id
    assert attrs["url"] =~ "https://cdn.test/kiln-test/"

    objects = objects(ctx.bucket)
    refute Map.has_key?(objects, path), "the staging object must be deleted"
    # The ingested copy went to the PUBLIC bucket under its own key.
    assert Enum.any?(Map.keys(objects), &String.starts_with?(&1, "/kiln-test/"))

    id = json_response(conn, 201)["data"]["id"]
    assert CMS.get_media_item!(id, actor: ctx.editor).uploaded_by_id == ctx.editor.id
  end

  test "a token completes once", ctx do
    %{data: data, path: path} = begin(ctx, @png)
    put_object(ctx.bucket, path, @png)

    post_json(build_conn(), ctx.key, "/api/media/uploads/complete", %{token: data["token"]})
    |> json_response(201)

    again =
      post_json(build_conn(), ctx.key, "/api/media/uploads/complete", %{token: data["token"]})

    assert json_response(again, 422)["errors"] |> hd() |> Map.fetch!("code") == "not_uploaded"

    # The claim stays on the job, which is due at once and finds nothing
    # left to delete.
    job = cleanup_job(path)
    assert job.state == "scheduled" and is_binary(job.meta["claim"])
    assert %{success: 1} = run_due_media_jobs()
    assert complete(ctx, data["token"]) |> error_code(422) == "not_uploaded"
  end

  describe "the cleanup job and a completion (#2724)" do
    test "a cleanup already due is not claimed: a stager may have selected it", ctx do
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)

      # Due now: a stager's select may already hold the row, and a claim
      # committing under it would not stop it being staged.
      set_scheduled_at(path, DateTime.utc_now())
      original = cleanup_job(path)

      assert complete(ctx, data["token"]) |> error_code(422) == "not_uploaded"
      assert media_count(ctx) == 0

      job = cleanup_job(path)
      assert job.meta == original.meta
      assert job.scheduled_at == original.scheduled_at
      assert %{success: 1} = run_due_media_jobs()
      refute Map.has_key?(objects(ctx.bucket), path)
    end

    test "the cleanup comes due mid-copy and is held off until the completion finishes", ctx do
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)

      # The token is about to expire: its cleanup is due in thirty seconds,
      # comfortably past the claim's stager margin.
      original = DateTime.add(DateTime.utc_now(), 30)
      set_scheduled_at(path, original)

      during_copy(ctx, fn ->
        # A stager a minute on: past the cleanup's own schedule, inside the lease.
        assert %{success: 0} = run_due_media_jobs(DateTime.add(DateTime.utc_now(), 60))
        assert Map.has_key?(objects(ctx.bucket), path)

        job = cleanup_job(path)
        assert is_binary(job.meta["claim"])
        assert DateTime.compare(job.scheduled_at, DateTime.utc_now()) == :gt
      end)

      assert complete(ctx, data["token"]) |> json_response(201)
      assert media_count(ctx) == 1
      refute Map.has_key?(objects(ctx.bucket), path)

      # Settled: due now, the claim kept, and it runs to completion.
      job = cleanup_job(path)
      assert job.state == "scheduled" and is_binary(job.meta["claim"])
      assert DateTime.compare(job.scheduled_at, original) == :lt
      assert %{success: 1} = run_due_media_jobs()
    end

    test "the heartbeat renews the lease for as long as the completion runs", ctx do
      short_lease(5_400, 50)
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)

      during_copy(ctx, fn ->
        first = cleanup_job(path).scheduled_at
        Process.sleep(1_200)

        renewed = cleanup_job(path).scheduled_at
        assert DateTime.compare(renewed, first) == :gt
        assert DateTime.compare(renewed, DateTime.utc_now()) == :gt
        # A stager past the first lease's end: without renewals the job would
        # be due by then.
        assert %{success: 0} = run_due_media_jobs(DateTime.add(first, 500, :millisecond))
      end)

      assert complete(ctx, data["token"]) |> json_response(201)
      assert media_count(ctx) == 1
    end

    test "a claim lost mid-copy aborts the completion with a retry-from-the-start 502", ctx do
      short_lease(5_400, 50)
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)

      during_copy(ctx, fn ->
        # A stager whose clock is past even the token's expiry, or a heartbeat
        # that stalled past its lease: the job runs and deletes the object
        # under the copy.
        later = DateTime.add(DateTime.utc_now(), KilnCMS.Media.DirectUpload.token_ttl() + 120)
        assert %{success: 1} = run_due_media_jobs(later)
        refute Map.has_key?(objects(ctx.bucket), path)
        # Long enough for the heartbeat's next renewal to find the claim gone.
        Process.sleep(200)
      end)

      conn = complete(ctx, data["token"])
      assert error_code(conn, 502) == "storage_failed"

      assert json_response(conn, 502)["errors"] |> hd() |> Map.fetch!("detail") =~
               "Start it again"

      assert media_count(ctx) == 0

      assert complete(ctx, data["token"]) |> error_code(422) == "not_uploaded"
    end

    test "the claim is asked again after the copy, not read from the last beat", ctx do
      # No beat lands during this completion, so its flag never moves.
      short_lease(300_000, 60_000)
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)

      during_copy(ctx, fn ->
        # The job has been staged and is running; it has not deleted yet.
        from(j in Oban.Job, where: j.id == ^cleanup_job(path).id)
        |> KilnCMS.Repo.update_all(set: [state: "executing"])
      end)

      assert complete(ctx, data["token"]) |> error_code(502) == "storage_failed"
      assert media_count(ctx) == 0
    end

    test "a completion that dies leaves its claim to lapse, and the job then deletes", ctx do
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)

      # Claimed with no heartbeat and never settled: what a completion that
      # died mid-copy leaves behind.
      assert {:ok, _claim} = StagedUploadClaim.claim(staging_key(path))

      assert %{success: 0} = run_due_media_jobs()
      assert complete(ctx, data["token"]) |> error_code(422) == "not_uploaded"
      assert Map.has_key?(objects(ctx.bucket), path)

      # The lease lapses.
      set_scheduled_at(path, DateTime.add(DateTime.utc_now(), -1))
      assert %{success: 1} = run_due_media_jobs()
      refute Map.has_key?(objects(ctx.bucket), path)

      assert complete(ctx, data["token"]) |> error_code(422) == "not_uploaded"
      assert media_count(ctx) == 0
    end

    test "a concurrent second completion is refused, and one item is created", ctx do
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)
      test = self()

      during_copy(ctx, fn ->
        second = Task.async(fn -> complete(ctx, data["token"]) end) |> Task.await()
        send(test, {:second, second})
      end)

      assert complete(ctx, data["token"]) |> json_response(201)
      assert_received {:second, second}
      assert error_code(second, 422) == "not_uploaded"
      assert media_count(ctx) == 1
    end

    test "a raise before the staged object is found does not spend the token", ctx do
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)
      original = cleanup_job(path)

      # The one-byte size probe raises; every other request is the bucket's.
      Req.Test.stub(KilnCMS.Storage.S3, fn conn ->
        if Plug.Conn.get_req_header(conn, "range") == ["bytes=0-0"],
          do: raise("size probe exploded"),
          else: s3_request(conn, ctx.bucket, ctx.hooks)
      end)

      assert_raise RuntimeError, "size probe exploded", fn ->
        complete(ctx, data["token"])
      end

      # The claim is given back and the original schedule restored.
      job = cleanup_job(path)
      assert job.meta == original.meta
      assert job.scheduled_at == original.scheduled_at

      fake_s3(ctx.bucket, ctx.hooks)
      assert complete(ctx, data["token"]) |> json_response(201)
      assert media_count(ctx) == 1
    end

    test "a store that fails the size probe answers a retryable 503, and the token still completes",
         ctx do
      # ExAws retries a 5xx itself; two quick attempts keep the test fast and
      # still send the failure through that retry.
      fast_ex_aws_retries()
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)
      original = cleanup_job(path)

      # Every probe fails until the flag flips, however many attempts ExAws makes.
      {:ok, failing?} = Agent.start_link(fn -> true end)

      Req.Test.stub(KilnCMS.Storage.S3, fn conn ->
        if Plug.Conn.get_req_header(conn, "range") == ["bytes=0-0"] and Agent.get(failing?, & &1),
          do: Plug.Conn.send_resp(conn, 500, ""),
          else: s3_request(conn, ctx.bucket, ctx.hooks)
      end)

      conn = complete(ctx, data["token"])

      assert %{"code" => "storage_unavailable", "detail" => detail} =
               json_response(conn, 503)["errors"] |> hd()

      assert detail =~ "retry this completion"
      assert get_resp_header(conn, "retry-after") == ["5"]
      assert media_count(ctx) == 0
      assert Map.has_key?(objects(ctx.bucket), path)

      # Not spent: the claim is given back and the original schedule restored.
      job = cleanup_job(path)
      assert job.meta == original.meta
      assert job.scheduled_at == original.scheduled_at

      Agent.update(failing?, fn _ -> false end)
      assert complete(ctx, data["token"]) |> json_response(201)
      assert media_count(ctx) == 1
      refute Map.has_key?(objects(ctx.bucket), path)
    end

    test "a 403 on the size probe is retryable too, not not_uploaded", ctx do
      # What S3 answers for a key never PUT when the credentials lack
      # `s3:ListBucket`: it can't be told from a refusal, so it is retried
      # (until the token expires and its cleanup runs).
      fast_ex_aws_retries()
      %{data: data, path: path} = begin(ctx, @png)

      Req.Test.stub(KilnCMS.Storage.S3, fn conn ->
        if Plug.Conn.get_req_header(conn, "range") == ["bytes=0-0"],
          do: Plug.Conn.send_resp(conn, 403, ""),
          else: s3_request(conn, ctx.bucket, ctx.hooks)
      end)

      assert complete(ctx, data["token"]) |> error_code(503) == "storage_unavailable"

      fake_s3(ctx.bucket, ctx.hooks)
      put_object(ctx.bucket, path, @png)
      assert complete(ctx, data["token"]) |> json_response(201)
    end

    # #3990: a bucket that isn't there answers 404 like an object never PUT.
    test "a missing bucket is retryable; a missing object is not_uploaded", ctx do
      %{data: data, path: path} = begin(ctx, @png)

      answer = fn code ->
        Req.Test.stub(KilnCMS.Storage.S3, fn conn ->
          Plug.Conn.send_resp(conn, 404, "<Error><Code>#{code}</Code></Error>")
        end)
      end

      answer.("NoSuchBucket")
      assert complete(ctx, data["token"]) |> error_code(503) == "storage_unavailable"

      answer.("NoSuchKey")
      assert complete(ctx, data["token"]) |> error_code(422) == "not_uploaded"

      fake_s3(ctx.bucket, ctx.hooks)
      put_object(ctx.bucket, path, @png)
      assert complete(ctx, data["token"]) |> json_response(201)
    end

    # #4019. `fail` answers the copy's requests; the size probe gets through.
    defp failing_copy(ctx, fail) do
      Req.Test.stub(KilnCMS.Storage.S3, fn conn ->
        if conn.method == "GET" and
             Plug.Conn.get_req_header(conn, "range") != ["bytes=0-0"],
           do: fail.(conn),
           else: s3_request(conn, ctx.bucket, ctx.hooks)
      end)
    end

    defp s3_error(conn, status, code),
      do: Plug.Conn.send_resp(conn, status, "<Error><Code>#{code}</Code></Error>")

    test "a store that fails during the copy keeps the object and the token", ctx do
      fast_ex_aws_retries()
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)
      original = cleanup_job(path)

      for {status, code} <- [
            {500, "InternalError"},
            {404, "NoSuchBucket"},
            {403, "AccessDenied"},
            # A proxy's 404 names nothing.
            {404, ""}
          ] do
        failing_copy(ctx, &s3_error(&1, status, code))
        conn = complete(ctx, data["token"])
        assert error_code(conn, 503) == "storage_unavailable"
        assert get_resp_header(conn, "retry-after") == ["5"]
        assert media_count(ctx) == 0
        assert Map.has_key?(objects(ctx.bucket), path)

        job = cleanup_job(path)
        assert job.meta == original.meta
        assert job.scheduled_at == original.scheduled_at
      end

      fake_s3(ctx.bucket, ctx.hooks)
      assert complete(ctx, data["token"]) |> json_response(201)
      refute Map.has_key?(objects(ctx.bucket), path)
      assert complete(ctx, data["token"]) |> error_code(422) == "not_uploaded"
      assert media_count(ctx) == 1
    end

    test "a store that fails partway through the copy does too", ctx do
      fast_ex_aws_retries()
      # More than one 8 MB read; the bytes are a PNG only up to its end.
      bytes = @png <> :binary.copy(<<0>>, 9 * 1024 * 1024)
      %{data: data, path: path} = begin(ctx, bytes)
      put_object(ctx.bucket, path, bytes)

      failing_copy(ctx, fn conn ->
        case Plug.Conn.get_req_header(conn, "range") do
          ["bytes=0-" <> _rest] -> s3_request(conn, ctx.bucket, ctx.hooks)
          _second -> s3_error(conn, 503, "SlowDown")
        end
      end)

      assert complete(ctx, data["token"]) |> error_code(503) == "storage_unavailable"
      assert media_count(ctx) == 0
      assert Map.has_key?(objects(ctx.bucket), path)
    end

    test "an object gone by the copy is not_uploaded, and spends the token", ctx do
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)
      failing_copy(ctx, &s3_error(&1, 404, "NoSuchKey"))

      assert complete(ctx, data["token"]) |> error_code(422) == "not_uploaded"
      refute Map.has_key?(objects(ctx.bucket), path)
      assert is_binary(cleanup_job(path).meta["claim"])
    end

    test "a claim lost during a copy that fails is still a lost claim", ctx do
      # No beat lands, so only asking the database finds it out.
      short_lease(300_000, 60_000)
      fast_ex_aws_retries()

      for {status, code} <- [{500, "InternalError"}, {404, "NoSuchKey"}] do
        %{data: data, path: path} = begin(ctx, @png)
        put_object(ctx.bucket, path, @png)

        failing_copy(ctx, fn conn ->
          from(j in Oban.Job, where: j.id == ^cleanup_job(path).id)
          |> KilnCMS.Repo.update_all(set: [state: "executing"])

          s3_error(conn, status, code)
        end)

        assert complete(ctx, data["token"]) |> error_code(502) == "storage_failed"
        refute Map.has_key?(objects(ctx.bucket), path)
        assert media_count(ctx) == 0
      end
    end

    test "a raise during the copy deletes the object and spends the token", ctx do
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)
      failing_copy(ctx, fn _conn -> raise "copy exploded" end)

      assert_raise RuntimeError, "copy exploded", fn -> complete(ctx, data["token"]) end
      refute Map.has_key?(objects(ctx.bucket), path)

      fake_s3(ctx.bucket, ctx.hooks)
      assert complete(ctx, data["token"]) |> error_code(422) == "not_uploaded"
    end

    test "an empty staged object is a size mismatch, not a retry", ctx do
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, "")

      # S3 refuses `bytes=0-0` of an empty object with 416, and the adapter
      # confirms the size with a HEAD.
      Req.Test.stub(KilnCMS.Storage.S3, fn conn ->
        case {conn.method, Plug.Conn.get_req_header(conn, "range")} do
          {"GET", ["bytes=0-0"]} ->
            Plug.Conn.send_resp(conn, 416, "")

          {"HEAD", _range} ->
            conn
            |> Plug.Conn.put_resp_header("content-length", "0")
            |> Plug.Conn.send_resp(200, "")

          _other ->
            s3_request(conn, ctx.bucket, ctx.hooks)
        end
      end)

      assert complete(ctx, data["token"]) |> error_code(422) == "size_mismatch"
      refute Map.has_key?(objects(ctx.bucket), path)
      assert complete(ctx, data["token"]) |> error_code(422) == "not_uploaded"
    end

    test "complete refuses to run inside a transaction", ctx do
      %{data: data} = begin(ctx, @png)

      KilnCMS.Repo.transaction(fn ->
        assert_raise ArgumentError, ~r/inside a transaction/, fn ->
          KilnCMS.Media.DirectUpload.complete(data["token"], %{}, ctx.editor, nil)
        end
      end)
    end

    test "a completion before the PUT landed does not spend the token", ctx do
      %{data: data, path: path} = begin(ctx, @png)
      original = cleanup_job(path)

      assert complete(ctx, data["token"]) |> error_code(422) == "not_uploaded"

      # The claim is given back and the original schedule restored.
      job = cleanup_job(path)
      assert job.meta == original.meta
      assert job.scheduled_at == original.scheduled_at

      put_object(ctx.bucket, path, @png)
      assert complete(ctx, data["token"]) |> json_response(201)
      assert media_count(ctx) == 1
    end

    test "an expired token is refused and leaves the cleanup job alone", ctx do
      %{data: data, path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)
      original = cleanup_job(path)

      {:ok, claims} =
        Phoenix.Token.verify(KilnCMSWeb.Endpoint, "media direct upload", data["token"])

      expired =
        Phoenix.Token.sign(KilnCMSWeb.Endpoint, "media direct upload", claims,
          signed_at: System.system_time(:second) - KilnCMS.Media.DirectUpload.token_ttl() - 1
        )

      assert complete(ctx, expired) |> error_code(422) == "invalid_upload_token"

      job = cleanup_job(path)
      assert job.meta == original.meta
      assert job.scheduled_at == original.scheduled_at
      assert Map.has_key?(objects(ctx.bucket), path)
    end

    test "an upload never completed is deleted once its cleanup comes due", ctx do
      %{path: path} = begin(ctx, @png)
      put_object(ctx.bucket, path, @png)

      assert %{success: 0} = run_due_media_jobs()
      assert Map.has_key?(objects(ctx.bucket), path)

      at = DateTime.add(DateTime.utc_now(), KilnCMS.Media.DirectUpload.token_ttl() + 61)
      assert %{success: 1} = run_due_media_jobs(at)
      refute Map.has_key?(objects(ctx.bucket), path)
    end
  end

  test "a token is bound to the credential's user", ctx do
    %{data: data, path: path} = begin(ctx, @png)
    put_object(ctx.bucket, path, @png)

    other = mint(user(:editor), :read_write)
    conn = post_json(build_conn(), other, "/api/media/uploads/complete", %{token: data["token"]})

    assert json_response(conn, 422)["errors"] |> hd() |> Map.fetch!("code") ==
             "invalid_upload_token"

    # Not consumed by the refused attempt — the owner can still complete it.
    assert Map.has_key?(objects(ctx.bucket), path)
  end

  test "a staged object whose size differs from the one signed is refused and removed", ctx do
    %{data: data, path: path} = begin(ctx, @png)
    put_object(ctx.bucket, path, @png <> "trailing")

    conn =
      post_json(build_conn(), ctx.key, "/api/media/uploads/complete", %{token: data["token"]})

    assert json_response(conn, 422)["errors"] |> hd() |> Map.fetch!("code") == "size_mismatch"
    refute Map.has_key?(objects(ctx.bucket), path)
  end

  test "a declared size past the upload ceiling gets no URL", ctx do
    conn =
      post_json(ctx.conn, ctx.key, "/api/media/uploads", %{
        filename: "huge.mp4",
        byte_size: KilnCMS.Media.Ingest.max_upload_size() + 1
      })

    assert json_response(conn, 413)["errors"] |> hd() |> Map.fetch!("code") == "too_large"
  end

  test "a read-only key cannot begin", ctx do
    conn =
      post_json(ctx.conn, mint(ctx.editor, :read), "/api/media/uploads", %{
        filename: "a.png",
        byte_size: 10
      })

    assert json_response(conn, 403)
  end

  test "the cleanup job deletes a staging key, and refuses any other key", ctx do
    put_object(ctx.bucket, "/#{@private_bucket}/direct-uploads/abc", "x")
    put_object(ctx.bucket, "/#{@private_bucket}/gated.pdf", "x")

    assert :ok = perform_job(KilnCMS.Media.StagedUploadCleanup, %{key: "direct-uploads/abc"})
    assert {:cancel, _} = perform_job(KilnCMS.Media.StagedUploadCleanup, %{key: "gated.pdf"})

    objects = objects(ctx.bucket)
    refute Map.has_key?(objects, "/#{@private_bucket}/direct-uploads/abc")
    assert Map.has_key?(objects, "/#{@private_bucket}/gated.pdf")
  end
end
