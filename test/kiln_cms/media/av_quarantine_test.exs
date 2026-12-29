defmodule KilnCMS.Media.AVQuarantineTest do
  @moduledoc """
  The deferred A/V metadata strip behind a quarantine (#1122): `Ingest` stages
  the upload privately as `quarantined: true`, every non-editor read surface
  refuses it, `AVStripWorker` promotes and releases it, and `QuarantineReaper`
  removes one that never completes.

  `async: false` — swaps `:av_metadata_strip` (VM-global), the Local storage
  roots and, in some tests, the storage adapter itself (`HookedStorage`).
  """
  use KilnCMSWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Media.{AVStripWorker, Ingest, QuarantineReaper}
  alias KilnCMS.Storage
  alias KilnCMS.Test.HookedStorage

  setup do
    root = Path.join(System.tmp_dir!(), "kiln_q_#{System.unique_integer([:positive])}")

    private_root =
      Path.join(System.tmp_dir!(), "kiln_q_priv_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    File.mkdir_p!(private_root)

    # Another item's file: an empty directory reads as a volume not mounted.
    File.write!(Path.join(private_root, "other.bin"), "x")

    Application.put_env(:kiln_cms, KilnCMS.Storage.Local,
      root: root,
      private_root: private_root,
      base_url: "/uploads"
    )

    previous_mode = Application.get_env(:kiln_cms, :av_metadata_strip, :sync)
    previous_require = Application.fetch_env(:kiln_cms, :require_av_metadata_strip)
    Application.put_env(:kiln_cms, :av_metadata_strip, :deferred)
    Application.put_env(:kiln_cms, :require_av_metadata_strip, false)

    on_exit(fn ->
      File.rm_rf!(root)
      File.rm_rf!(private_root)
      Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
      Application.put_env(:kiln_cms, :av_metadata_strip, previous_mode)

      case previous_require do
        {:ok, value} -> Application.put_env(:kiln_cms, :require_av_metadata_strip, value)
        :error -> Application.delete_env(:kiln_cms, :require_av_metadata_strip)
      end
    end)

    :ok
  end

  defp user(attrs) do
    email = "q-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: email,
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now()
        },
        attrs
      )
    )

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{
          "email" => email,
          "password" => "password123456"
        },
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  # Minimal ISO-BMFF: a 4-byte size, `ftyp`, then an allowlisted brand. Sniffs
  # as video/mp4; ffmpeg cannot remux it (no `moov`), which is the point for
  # the "could not strip" branches below.
  defp mp4_path do
    path = Path.join(System.tmp_dir!(), "q-#{System.unique_integer([:positive])}.mp4")
    File.write!(path, <<0, 0, 0, 24>> <> "ftyp" <> "isom" <> String.duplicate("\0", 64))
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp quarantined_upload!(actor) do
    {:ok, item} = Ingest.store_file(mp4_path(), "clip.mp4", actor: actor)
    item
  end

  # A REAL clip, which the fixture above deliberately is not. `testsrc` at
  # 64x48 for one second is ~3 KB and takes milliseconds; ffmpeg can actually
  # remux it, which is the only way to reach the promote-the-stripped-copy
  # path — every existing test here goes down the "could not remux" branch.
  defp real_mp4_path do
    path = Path.join(System.tmp_dir!(), "q-real-#{System.unique_integer([:positive])}.mp4")

    {_out, 0} =
      System.cmd(
        "ffmpeg",
        ~w(-hide_banner -loglevel error -y -f lavfi -i testsrc=size=64x48:rate=10:duration=1
           -pix_fmt yuv420p) ++ [path],
        stderr_to_stdout: true
      )

    on_exit(fn -> File.rm(path) end)
    path
  end

  defp real_quarantined_upload!(actor) do
    {:ok, item} = Ingest.store_file(real_mp4_path(), "real.mp4", actor: actor)
    item
  end

  defp strip_job_args(item),
    do: %{"media_item_id" => item.id, "org_id" => item.org_id, "ext" => ".mp4"}

  # A strip job's args without an item, for `timeout/1`, which reads only them.
  defp strip_args(extra),
    do: Map.merge(%{"media_item_id" => Ecto.UUID.generate(), "ext" => ".mp4"}, extra)

  # Sets the S3 part throughput floor `AVStripWorker.timeout/1` scales by,
  # for the rest of the test (VM-global config; this module is async: false).
  defp with_upload_floor(bytes_per_second) do
    original = Application.get_env(:kiln_cms, KilnCMS.Storage.S3)

    on_exit(fn ->
      if original,
        do: Application.put_env(:kiln_cms, KilnCMS.Storage.S3, original),
        else: Application.delete_env(:kiln_cms, KilnCMS.Storage.S3)
    end)

    Application.put_env(
      :kiln_cms,
      KilnCMS.Storage.S3,
      Keyword.put(original || [], :part_min_bytes_per_second, bytes_per_second)
    )
  end

  defp s3_404(body), do: {:http_error, 404, %{status_code: 404, body: body}}

  # Installs `HookedStorage` as the storage adapter, with `hook` as its
  # private-range behaviour, for the rest of the test.
  defp hooked_storage(hook), do: HookedStorage.install(%{fetch_private_range: hook})

  describe "Ingest under :deferred" do
    test "stages the upload privately as quarantined, queues the strip and NOT derivation" do
      actor = user(%{role: :editor})
      item = quarantined_upload!(actor)

      assert item.quarantined
      assert item.content_type == "video/mp4"

      # The bytes are in PRIVATE storage only; the public key — which `url`
      # points at — has nothing behind it.
      assert {:ok, _bytes} = Storage.fetch_private(item.storage_key)
      assert {:error, _} = Storage.fetch(item.storage_key)

      # The strip job is queued, the derivation jobs are not (they would fetch
      # a public key with nothing behind it).
      assert [%{worker: "KilnCMS.Media.AVStripWorker", args: args}] =
               all_enqueued(worker: AVStripWorker)

      assert args["media_item_id"] == item.id
      # The worker cancels a job without the item's org (#1658).
      assert args["org_id"] == item.org_id
      # What the job's timeout scales by (#3337).
      assert args["byte_size"] == item.byte_size
      assert is_integer(args["byte_size"]) and args["byte_size"] > 0
      assert all_enqueued(worker: KilnCMS.Media.AVWorker) == []
    end

    @tag :ffmpeg
    test "a remuxable upload is promoted as its STRIPPED copy, and released" do
      # The other tests here upload a file ffmpeg cannot remux, so they all
      # land on "stored with its metadata intact". This is the path that
      # actually strips: the promoted public blob is the remuxed file, not the
      # bytes that arrived.
      editor = user(%{role: :editor})
      item = real_quarantined_upload!(editor)
      {:ok, original} = Storage.fetch_private(item.storage_key)

      assert :ok = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})

      released = CMS.get_media_item!(item.id, actor: editor)
      refute released.quarantined

      # Promoted, private copy gone, and readable anonymously.
      assert {:ok, promoted} = Storage.fetch(item.storage_key)
      assert {:error, _} = Storage.fetch_private(item.storage_key)
      assert {:ok, _} = CMS.get_media_item(item.id, actor: nil)

      # The bytes changed: what is public is the remux, not the upload.
      refute promoted == original
      # And the row's size was re-measured from the stripped file rather than
      # left describing the upload.
      assert released.byte_size == byte_size(promoted)

      assert [%{args: av_args}] = all_enqueued(worker: KilnCMS.Media.AVWorker)
      assert av_args["org_id"] == item.org_id
    end

    test "a large object on a slow floor gets the time its two copies need (#3337)" do
      # 64 MiB at 32 KiB/s: 2,048 s each way, plus the remux deadline and a
      # five-minute margin. A flat 10 minutes killed this job every attempt.
      with_upload_floor(32 * 1024)
      bytes = 64 * 1024 * 1024

      expected =
        2 * 2_048_000 + KilnCMS.AVProcessor.wall_clock_ms() + :timer.minutes(5)

      timeout = AVStripWorker.timeout(%Oban.Job{args: strip_args(%{"byte_size" => bytes})})

      assert timeout == expected
      assert timeout > :timer.minutes(10)
    end

    test "a small object keeps the 10-minute floor" do
      with_upload_floor(32 * 1024)

      assert AVStripWorker.timeout(%Oban.Job{args: strip_args(%{"byte_size" => 1_000_000})}) ==
               :timer.minutes(10)
    end

    test "a job queued before byte_size existed scales by its max_bytes, or keeps 10 minutes" do
      with_upload_floor(16 * 1024)
      bytes = 64 * 1024 * 1024

      assert AVStripWorker.timeout(%Oban.Job{args: strip_args(%{"max_bytes" => bytes})}) ==
               AVStripWorker.timeout(%Oban.Job{args: strip_args(%{"byte_size" => bytes})})

      assert AVStripWorker.timeout(%Oban.Job{args: strip_args(%{"max_bytes" => nil})}) ==
               :timer.minutes(10)

      assert AVStripWorker.timeout(%Oban.Job{args: strip_args(%{})}) == :timer.minutes(10)
      assert AVStripWorker.timeout(%Oban.Job{}) == :timer.minutes(10)
    end

    test "byte_size wins over max_bytes when both are present" do
      with_upload_floor(16 * 1024)

      assert AVStripWorker.timeout(%Oban.Job{
               args: strip_args(%{"byte_size" => 1_000, "max_bytes" => 500_000_000})
             }) == :timer.minutes(10)
    end

    test "the timeout is capped at 2 hours, inside Oban.Lifeline's default rescue window" do
      # 500 MB at 1 KiB/s would be about 11.5 days.
      with_upload_floor(1024)

      capped = AVStripWorker.timeout(%Oban.Job{args: strip_args(%{"byte_size" => 500_000_000})})
      assert capped == :timer.hours(2)
      assert capped == AVStripWorker.max_timeout_ms()

      # `oban_lifeline_test.exs` samples `timeout/1` with empty args only, so
      # it never sees this path. A cap past the rescue window would have a
      # live strip rescued and run a second time alongside the first.
      assert capped + :timer.minutes(15) < KilnCMS.Application.oban_rescue_after()
    end

    @tag :ffmpeg
    test "a remux inside the cap passes the check and is promoted" do
      # The companion to the refusal below: with a generous ceiling the size
      # check has to *pass* rather than be skipped, which is a different clause
      # from the `nil` (no cap) the other tests exercise.
      editor = user(%{role: :editor})
      item = real_quarantined_upload!(editor)
      args = item |> strip_job_args() |> Map.put("max_bytes", 50_000_000)

      assert :ok = AVStripWorker.perform(%Oban.Job{args: args})

      refute CMS.get_media_item!(item.id, actor: editor).quarantined
      assert {:ok, _} = Storage.fetch(item.storage_key)
    end

    @tag :ffmpeg
    test "a remux that outgrows the size cap is refused, not quietly published" do
      # `max_bytes` is the ceiling `max_upload_size/0` advertises, re-checked
      # here because a remux can come out LARGER than what arrived. One byte
      # makes the point without needing a large fixture.
      editor = user(%{role: :editor})
      item = real_quarantined_upload!(editor)
      args = item |> strip_job_args() |> Map.put("max_bytes", 1)

      log =
        capture_log(fn ->
          assert :ok = AVStripWorker.perform(%Oban.Job{args: args})
        end)

      assert log =~ "exceeds the size cap"

      # Refused means gone now — row and both blobs — not left quarantined for
      # the reaper.
      assert {:error, _} = CMS.get_media_item(item.id, actor: editor)
      assert {:error, _} = Storage.fetch_private(item.storage_key)
      assert {:error, _} = Storage.fetch(item.storage_key)
      assert all_enqueued(worker: KilnCMS.Media.AVWorker) == []
    end

    test "a private blob that vanished before the job ran is logged, not retried forever" do
      # The reaper owns the row in this case. The job must not raise (three
      # attempts of a crash, then a dead job) and must not promote nothing.
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)
      Storage.delete_private(item.storage_key)

      log =
        capture_log(fn ->
          assert :ok = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
        end)

      assert log =~ "private blob unreadable"

      # Still quarantined, nothing published, nothing queued.
      assert CMS.get_media_item!(item.id, actor: editor).quarantined
      assert {:error, _} = Storage.fetch(item.storage_key)
      assert all_enqueued(worker: KilnCMS.Media.AVWorker) == []
    end

    # #2723: only a blob that is definitely missing completes the job. A read
    # that merely failed is retried, and the upload is still there to strip.
    test "a transient read error fails the job for a retry, and keeps the upload" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)
      hooked_storage({:error, :eio})

      log =
        capture_log(fn ->
          assert {:error, :eio} = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
        end)

      assert log =~ "will retry"
      refute log =~ "private blob unreadable"

      assert CMS.get_media_item!(item.id, actor: editor).quarantined
      assert {:ok, _} = Storage.fetch_private(item.storage_key)
      assert {:error, _} = Storage.fetch(item.storage_key)
    end

    test "an object store's NoSuchKey, or a :not_found, completes the job like a missing file" do
      editor = user(%{role: :editor})

      for reason <- [s3_404("<Code>NoSuchKey</Code>"), :not_found] do
        item = quarantined_upload!(editor)
        hooked_storage({:error, reason})

        log =
          capture_log(fn ->
            assert :ok = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
          end)

        assert log =~ "private blob unreadable"
        assert CMS.get_media_item!(item.id, actor: editor).quarantined
      end
    end

    # #3990: these say the store is missing, or don't say what is.
    test "a missing bucket, and a 404 that names nothing, fail the job for a retry" do
      editor = user(%{role: :editor})

      for reason <- [s3_404("<Code>NoSuchBucket</Code>"), s3_404("")] do
        item = quarantined_upload!(editor)
        hooked_storage({:error, reason})

        log =
          capture_log(fn ->
            assert {:error, {:http_error, 404}} =
                     AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
          end)

        assert log =~ "will retry"
        assert CMS.get_media_item!(item.id, actor: editor).quarantined
      end
    end

    test "a store's refusal is kept and logged by its status, not its answer" do
      editor = user(%{role: :editor})
      answer = {:http_error, 403, %{status_code: 403, body: "S3NTINEL"}}

      hooks = [
        %{fetch_private_range: {:error, answer}},
        %{store: {:error, answer}},
        # The upload is purged meanwhile, and neither copy can be deleted.
        %{
          store: fn -> :purge end,
          delete: {:error, answer},
          delete_private: {:error, answer}
        }
      ]

      for hook <- hooks do
        item = quarantined_upload!(editor)

        hook =
          if is_function(hook[:store]),
            do: %{hook | store: fn -> assert QuarantineReaper.reap(item, "test") end},
            else: hook

        HookedStorage.install(hook)

        log =
          capture_log([level: :info], fn ->
            assert AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)}) in [
                     {:error, {:http_error, 403}},
                     # An unstripped promotion hands back the store's own tuple.
                     {:error, {:error, {:http_error, 403}}},
                     :ok
                   ]
          end)

        assert log =~ "{:http_error, 403}"
        refute log =~ "S3NTINEL"
      end
    end

    test ":sync (the default) is unchanged — the item lands released, publicly stored" do
      Application.put_env(:kiln_cms, :av_metadata_strip, :sync)
      actor = user(%{role: :editor})

      capture_log(fn ->
        {:ok, item} = Ingest.store_file(mp4_path(), "clip.mp4", actor: actor)
        refute item.quarantined
        assert {:ok, _} = Storage.fetch(item.storage_key)
        assert all_enqueued(worker: AVStripWorker) == []
      end)
    end

    test "an image is never quarantined, whatever the mode" do
      actor = user(%{role: :editor})
      png = Path.join(System.tmp_dir!(), "q-#{System.unique_integer([:positive])}.png")
      # 1x1 PNG.
      File.write!(
        png,
        Base.decode64!(
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
        )
      )

      on_exit(fn -> File.rm(png) end)

      {:ok, item} = Ingest.store_file(png, "dot.png", actor: actor)
      refute item.quarantined
    end
  end

  # The strip's public copy, put at the item's key without running the strip.
  defp promote_by_hand(item) do
    {:ok, bytes} = Storage.fetch_private(item.storage_key)
    public = Path.join(System.tmp_dir!(), "q-public-#{System.unique_integer([:positive])}")
    File.write!(public, bytes)
    on_exit(fn -> File.rm(public) end)
    {:ok, _} = Storage.store(item.storage_key, public)
  end

  defp age!(item) do
    old =
      DateTime.add(DateTime.utc_now(), -(QuarantineReaper.max_age_hours() + 1) * 3600, :second)

    Ash.Seed.update!(item, %{inserted_at: old})
  end

  # As many strips the sweep asked for have failed as the reaper needs, and the
  # upload's own job is over.
  defp failed_strips!(item) do
    strip_job!(item, state: "discarded", attempted_at: DateTime.utc_now())
    Ash.Seed.update!(item, %{derive_attempts: QuarantineReaper.max_failed_strips()})
  end

  # Moves the strip job `Ingest` queued for `item` into `state`.
  defp strip_job!(item, state: state, attempted_at: attempted_at) do
    import Ecto.Query, only: [from: 2]

    {1, _} =
      KilnCMS.Repo.update_all(
        from(j in Oban.Job,
          where:
            j.worker == "KilnCMS.Media.AVStripWorker" and
              fragment("?->>'media_item_id'", j.args) == ^item.id
        ),
        set: [state: state, attempted_at: attempted_at, attempt: 1]
      )
  end

  defp all_enqueued(opts) do
    worker = Keyword.fetch!(opts, :worker) |> inspect()

    Oban.Job
    |> KilnCMS.Repo.all()
    |> Enum.filter(&(&1.worker == worker and &1.state in ["available", "scheduled"]))
  end

  describe "a quarantined item is unreachable from every non-editor read surface" do
    test "the read policy hides it from anonymous and audience-holding readers, not editors" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)

      # Editors see it (the library shows it as processing).
      assert {:ok, %{quarantined: true}} = CMS.get_media_item(item.id, actor: editor)

      # Anonymous — a `:public` item would be readable — is refused.
      assert {:error, _} = CMS.get_media_item(item.id, actor: nil)

      assert CMS.list_media_items!(actor: nil) |> Enum.map(& &1.id) |> Enum.member?(item.id) ==
               false

      # An audience-holding viewer, likewise (`MediaInAudience` excludes it).
      viewer = user(%{role: :viewer, audiences: [:member]})
      assert {:error, _} = CMS.get_media_item(item.id, actor: viewer)
    end

    test "/media/:id/download and /stream are 404 for everyone, even an admin", %{conn: conn} do
      admin = user(%{role: :admin})
      item = quarantined_upload!(admin)

      conn = log_in(conn, admin)
      assert conn |> get("/media/#{item.id}/download") |> response(404)
      assert conn |> get("/media/#{item.id}/stream") |> response(404)
    end
  end

  describe "AVStripWorker" do
    # ffmpeg is present on this host but cannot remux the minimal fixture, so
    # the strip fails as "this file could not be remuxed" — the branch the sync
    # path also has, applied one step later.
    @tag :ffmpeg
    test "promotes an un-remuxable upload as it arrived when the strip is not required, releases, derives" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)

      log =
        capture_log(fn ->
          assert :ok = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
        end)

      assert log =~ "container metadata intact"

      released = CMS.get_media_item!(item.id, actor: editor)
      refute released.quarantined
      # Promoted to the public key, private copy gone.
      assert {:ok, _} = Storage.fetch(item.storage_key)
      assert {:error, _} = Storage.fetch_private(item.storage_key)
      # Now readable anonymously, and derivation is queued.
      assert {:ok, _} = CMS.get_media_item(item.id, actor: nil)
      assert [_] = all_enqueued(worker: KilnCMS.Media.AVWorker)
    end

    @tag :ffmpeg
    test "REFUSES under require_av_metadata_strip: row purged, private blob deleted" do
      Application.put_env(:kiln_cms, :require_av_metadata_strip, true)
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)

      log =
        capture_log(fn ->
          assert :ok = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
        end)

      assert log =~ "refused"
      assert {:error, _} = CMS.get_media_item(item.id, actor: editor)
      assert {:error, _} = Storage.fetch_private(item.storage_key)
      assert {:error, _} = Storage.fetch(item.storage_key)
      assert all_enqueued(worker: KilnCMS.Media.AVWorker) == []
    end

    # #2835: the row goes first, and the blob only once it has. Here the
    # item is released while its blob is being read, so the refusal's purge
    # is refused (`:purge_quarantined` takes only a quarantined row).
    test "a refusal whose purge fails keeps the private blob, and fails the job" do
      Application.put_env(:kiln_cms, :require_av_metadata_strip, true)
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)

      hooked_storage(fn ->
        CMS.release_media_quarantine(item, %{},
          actor: KilnCMS.Media.system(),
          tenant: item.org_id
        )
      end)

      log =
        capture_log(fn ->
          assert {:error, _} = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
        end)

      assert log =~ "could not be purged"
      assert {:ok, _} = CMS.get_media_item(item.id, actor: editor)
      assert {:ok, _} = Storage.fetch_private(item.storage_key)
    end

    test "is a no-op for an item that is gone or already released" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)

      # Released by someone else (a duplicate job, say): nothing to do, and the
      # public key is not touched.
      {:ok, _} =
        item
        |> Ash.Changeset.for_update(:release_quarantine, %{}, authorize?: false)
        |> Ash.update()

      assert :ok = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
      assert {:error, _} = Storage.fetch(item.storage_key)

      assert :ok =
               AVStripWorker.perform(%Oban.Job{
                 args: %{"media_item_id" => Ash.UUID.generate(), "org_id" => item.org_id}
               })
    end

    # #3068: the reaper (or an admin) purges the row after the strip has
    # stored the public copy and before it releases. The release comes back
    # stale, and the strip must take back what it published: nothing records
    # that key any more.
    test "a row purged between the promotion and the release has its public copy withdrawn" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)

      HookedStorage.install(%{store: fn -> assert QuarantineReaper.reap(item, "test") end})

      log =
        capture_log(fn ->
          assert :ok = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
        end)

      assert log =~
               "Media #{item.id} was purged while its strip ran; withdrew the copy at its " <>
                 "public key #{item.storage_key}."

      assert {:error, _} = CMS.get_media_item(item.id, actor: editor)
      assert {:error, _} = Storage.fetch(item.storage_key)
      assert {:error, _} = Storage.fetch_private(item.storage_key)
      assert all_enqueued(worker: KilnCMS.Media.AVWorker) == []
    end

    @tag :ffmpeg
    test "a row purged before a STRIPPED copy's release has that copy withdrawn too" do
      editor = user(%{role: :editor})
      item = real_quarantined_upload!(editor)

      HookedStorage.install(%{store: fn -> assert QuarantineReaper.reap(item, "test") end})

      log =
        capture_log(fn ->
          assert :ok = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
        end)

      assert log =~ "withdrew the copy at its public key #{item.storage_key}"
      assert {:error, _} = Storage.fetch(item.storage_key)
      assert {:error, _} = Storage.fetch_private(item.storage_key)
      assert all_enqueued(worker: KilnCMS.Media.AVWorker) == []
    end

    # The withdraw rests on a stale release meaning a hard-deleted row.
    # AshArchival filters no update, so a row trashed mid-strip is released
    # like any other, and keeps what was promoted for it.
    test "a row trashed between the promotion and the release is released, not withdrawn" do
      admin = user(%{role: :admin})
      item = quarantined_upload!(admin)

      HookedStorage.install(%{store: fn -> :ok = CMS.destroy_media_item(item, actor: admin) end})

      log =
        capture_log(fn ->
          assert :ok = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
        end)

      refute log =~ "withdrew"

      assert [%{quarantined: false}] =
               CMS.list_trashed_media_items!(actor: admin, query: [filter: [id: item.id]])

      assert {:ok, _} = Storage.fetch(item.storage_key)
    end

    # A strip that stored its public copy and then failed, timed out or was
    # killed before the release left that copy behind.
    test "reaping an upload deletes a copy an earlier strip left at its public key" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)
      promote_by_hand(item)

      capture_log(fn -> assert QuarantineReaper.reap(item, "test") end)

      assert {:error, _} = Storage.fetch(item.storage_key)
      assert {:error, _} = Storage.fetch_private(item.storage_key)
    end

    test "refusing an upload deletes a copy an earlier strip left at its public key" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)
      promote_by_hand(item)
      Application.put_env(:kiln_cms, :require_av_metadata_strip, true)

      capture_log(fn ->
        assert :ok = AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})
      end)

      assert {:error, _} = CMS.get_media_item(item.id, actor: editor)
      assert {:error, _} = Storage.fetch(item.storage_key)
      assert {:error, _} = Storage.fetch_private(item.storage_key)
    end

    # The branch a stale release on a trashed row would take, if a filter on
    # `:release_quarantine` ever made one: `:read` no longer finds the row,
    # but the trash still holds it, so nothing may be withdrawn.
    test "a stale release on a row only the trash holds withdraws nothing" do
      admin = user(%{role: :admin})
      item = quarantined_upload!(admin)
      promote_by_hand(item)
      :ok = CMS.destroy_media_item(item, actor: admin)

      log =
        capture_log(fn ->
          assert :ok = AVStripWorker.withdraw_if_gone(item, item.storage_key)
        end)

      refute log =~ "withdrew"
      assert {:ok, _} = Storage.fetch(item.storage_key)
      assert {:ok, _} = Storage.fetch_private(item.storage_key)
    end

    test "a stale release on a row :read still finds withdraws nothing" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)
      promote_by_hand(item)

      assert :ok = AVStripWorker.withdraw_if_gone(item, item.storage_key)

      assert {:ok, _} = Storage.fetch(item.storage_key)
      assert {:ok, _} = Storage.fetch_private(item.storage_key)
    end

    test "a withdraw whose public delete fails says so, and claims no withdrawal" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)
      promote_by_hand(item)
      HookedStorage.install(%{delete: {:error, :eio}})
      capture_log(fn -> assert QuarantineReaper.reap(item, "test") end)

      log =
        capture_log(fn ->
          assert :ok = AVStripWorker.withdraw_if_gone(item, item.storage_key)
        end)

      refute log =~ "withdrew"

      assert log =~
               "the copy at its public key #{item.storage_key} could not be deleted (:eio)"

      assert {:ok, _} = Storage.fetch(item.storage_key)
    end

    # The row check failing is the one case left to an operator: the job's
    # retry finds no row and completes, so it never comes back to the key.
    test "a row check that fails logs the key as a leak and withdraws nothing" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)
      promote_by_hand(item)

      # For the rest of the test's sandbox transaction, `media_items` can't be
      # found, so the check fails with a Postgrex error, as an unreachable
      # database would.
      KilnCMS.Repo.query!("SET LOCAL search_path TO pg_catalog")

      log =
        capture_log(fn ->
          assert {:error, %Postgrex.Error{}} =
                   AVStripWorker.withdraw_if_gone(item, item.storage_key)
        end)

      assert log =~ "Its public copy #{item.storage_key} will not be cleaned up automatically"
      refute log =~ "withdrew"
      assert {:ok, _} = Storage.fetch(item.storage_key)
      assert {:ok, _} = Storage.fetch_private(item.storage_key)
    end

    test "a store that fails is still the job's error when the row can't be checked" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)

      HookedStorage.install(%{
        store: fn ->
          # As above: every later query on `media_items` fails.
          KilnCMS.Repo.query!("SET LOCAL search_path TO pg_catalog")
          {:error, :eio}
        end
      })

      log =
        capture_log(fn ->
          assert {:error, reason} =
                   AVStripWorker.perform(%Oban.Job{args: strip_job_args(item)})

          assert reason in [:eio, {:error, :eio}]
        end)

      assert log =~ "delete #{item.storage_key} by hand"
      refute log =~ "release was stale"
      refute log =~ "withdrew"
      assert {:ok, _} = Storage.fetch_private(item.storage_key)
    end

    test "release_quarantine is system-only: an editor cannot release their own upload" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)

      assert {:error, %Ash.Error.Forbidden{}} =
               item
               |> Ash.Changeset.for_update(:release_quarantine, %{}, actor: editor)
               |> Ash.update()

      # Nor smuggle it through the ordinary update.
      assert {:error, _} = CMS.update_media_item(item, %{quarantined: false}, actor: editor)
      assert CMS.get_media_item!(item.id, actor: editor).quarantined
    end
  end

  describe "QuarantineReaper" do
    test "removes one older than the window whose strip keeps failing, and leaves a fresh one" do
      editor = user(%{role: :editor})
      stale = quarantined_upload!(editor)
      fresh = quarantined_upload!(editor)

      old =
        DateTime.add(DateTime.utc_now(), -(QuarantineReaper.max_age_hours() + 1) * 3600, :second)

      Ash.Seed.update!(stale, %{inserted_at: old})
      for item <- [stale, fresh], do: failed_strips!(item)

      log = capture_log(fn -> assert QuarantineReaper.run() == 1 end)
      assert log =~ "Reaping quarantined media #{stale.id}"

      assert {:error, _} = CMS.get_media_item(stale.id, actor: editor)
      assert {:error, _} = Storage.fetch_private(stale.storage_key)

      assert {:ok, %{quarantined: true}} = CMS.get_media_item(fresh.id, actor: editor)
      assert {:ok, _} = Storage.fetch_private(fresh.storage_key)
    end

    # #2835: the strip promoted and released the item after the reaper's
    # scan read it, and has not yet deleted the private copy. The reaper
    # holds the stale, still-quarantined struct; its purge is refused, and
    # nothing of the item may go.
    test "an item released after the scan read it keeps its row and both blobs" do
      editor = user(%{role: :editor})
      held = quarantined_upload!(editor)

      {:ok, original} = Storage.fetch_private(held.storage_key)
      public = Path.join(System.tmp_dir!(), "q-public-#{System.unique_integer([:positive])}")
      File.write!(public, original)
      on_exit(fn -> File.rm(public) end)

      {:ok, _} = Storage.store(held.storage_key, public)

      {:ok, _} =
        CMS.release_media_quarantine(held, %{},
          actor: KilnCMS.Media.system(),
          tenant: held.org_id
        )

      log = capture_log(fn -> refute QuarantineReaper.reap(held, "test") end)
      assert log =~ "Could not purge quarantined media #{held.id}"

      assert {:ok, %{quarantined: false}} = CMS.get_media_item(held.id, actor: editor)
      assert {:ok, _} = Storage.fetch(held.storage_key)
      assert {:ok, _} = Storage.fetch_private(held.storage_key)
    end

    # #3068: a strip running right now is left to finish; the next sweep
    # takes the row if it still needs taking.
    test "skips an item whose strip is executing now" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)
      age!(item)
      strip_job!(item, state: "executing", attempted_at: DateTime.utc_now())

      log = capture_log(fn -> assert QuarantineReaper.run() == 0 end)

      refute log =~ "Reaping quarantined media #{item.id}"
      assert {:ok, %{quarantined: true}} = CMS.get_media_item(item.id, actor: editor)
      assert {:ok, _} = Storage.fetch_private(item.storage_key)
    end

    # #3990: its outcome isn't known yet, however many failed before it.
    test "keeps an item whose strip is waiting to run, and says so" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)
      item |> age!() |> failed_strips!()

      for state <- ~w(available scheduled retryable suspended) do
        strip_job!(item, state: state, attempted_at: DateTime.utc_now())
        log = capture_log(fn -> assert QuarantineReaper.run() == 0 end)
        assert log =~ "(media #{item.id}): their metadata strip is queued or running"
      end

      assert {:ok, %{quarantined: true}} = CMS.get_media_item(item.id, actor: editor)
    end

    # A large upload's strip may run up to `AVStripWorker.max_timeout_ms/0`
    # (#3337). One still running 45 minutes in is legitimate, and reaping it
    # would lose the upload.
    test "skips an item whose strip started 45 minutes ago and is still executing" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)
      age!(item)

      strip_job!(item,
        state: "executing",
        attempted_at: DateTime.add(DateTime.utc_now(), -45 * 60)
      )

      log = capture_log(fn -> assert QuarantineReaper.run() == 0 end)

      refute log =~ "Reaping quarantined media #{item.id}"
      assert {:ok, %{quarantined: true}} = CMS.get_media_item(item.id, actor: editor)
      assert {:ok, _} = Storage.fetch_private(item.storage_key)
    end

    # Left `executing` by a node that died, with Lifeline off: it must not
    # hold the row for ever.
    test "reaps an item whose strip started longer ago than the running window" do
      editor = user(%{role: :editor})
      item = quarantined_upload!(editor)
      age!(item)

      started =
        DateTime.add(
          DateTime.utc_now(),
          -(QuarantineReaper.running_window_ms() + :timer.minutes(1)),
          :millisecond
        )

      failed_strips!(item)
      strip_job!(item, state: "executing", attempted_at: started)

      capture_log(fn -> assert QuarantineReaper.run() == 1 end)

      assert {:error, _} = CMS.get_media_item(item.id, actor: editor)
      assert {:error, _} = Storage.fetch_private(item.storage_key)
    end

    test "the running window covers the strip's longest timeout and ends before Lifeline's rescue" do
      window = QuarantineReaper.running_window_ms()

      assert window == AVStripWorker.max_timeout_ms() + :timer.minutes(15)
      assert window > AVStripWorker.max_timeout_ms()
      # Past the rescue window a job still `executing` is an orphan to the
      # rescuer; holding the row off longer would only keep a dead strip's
      # row alive.
      assert window < KilnCMS.Application.oban_rescue_after()
    end

    test "never touches a released item, however old" do
      editor = user(%{role: :editor})

      capture_log(fn ->
        Application.put_env(:kiln_cms, :av_metadata_strip, :sync)
        {:ok, item} = Ingest.store_file(mp4_path(), "clip.mp4", actor: editor)
        old = DateTime.add(DateTime.utc_now(), -48 * 3600, :second)
        Ash.Seed.update!(item, %{inserted_at: old})

        assert QuarantineReaper.run() == 0
        assert {:ok, _} = CMS.get_media_item(item.id, actor: editor)
      end)
    end
  end
end
