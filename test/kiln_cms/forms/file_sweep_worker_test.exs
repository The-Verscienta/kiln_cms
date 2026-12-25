defmodule KilnCMS.Forms.FileSweepWorkerTest do
  @moduledoc """
  The files of form entries go with their entries, whichever way those go, and
  a file in use never does (part of #2263).

  The sweep must not take "not there" for "deleted" either, as a store does
  when the bucket setting names another bucket or a volume isn't mounted. The
  store tests use private directories as buckets, as `StorageMarkerTest` does.
  """
  # async: false: the storage adapter and its roots are VM-global.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures

  alias KilnCMS.{CMS, Repo, SystemActor}
  alias KilnCMS.CMS.FormFile
  alias KilnCMS.Forms.FileSweepWorker
  alias KilnCMS.Storage.{Local, Marker}
  alias KilnCMS.Test.HookedStorage

  @moduletag :capture_log
  @moduletag :tmp_dir

  defmodule Bucket do
    @moduledoc false
    # A private directory as a bucket: a missing file is S3's `NoSuchKey`, and
    # deleting one works.
    alias KilnCMS.Storage.Local

    defdelegate store_private(key, path), to: Local
    defdelegate delete_private(key), to: Local
    defdelegate private_available?, to: Local

    def fetch_private(key), do: key |> Local.fetch_private() |> answer()

    def fetch_private_range(key, first, last),
      do: key |> Local.fetch_private_range(first, last) |> answer()

    defp answer({:error, :enoent}),
      do: {:error, {:http_error, 404, %{body: "<Code>NoSuchKey</Code>"}}}

    defp answer(other), do: other
  end

  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env(:kiln_cms, Local)
    private!(tmp, "private")

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:kiln_cms, Local, value)
        :error -> Application.delete_env(:kiln_cms, Local)
      end
    end)

    org = org("sweep")
    form = form!(org)
    %{org: org, form: form}
  end

  defp private!(tmp, name, opts \\ []) do
    dir = Path.join(tmp, name)
    File.mkdir_p!(dir)

    Application.put_env(
      :kiln_cms,
      Local,
      [root: Path.join(tmp, "public"), private_root: dir, base_url: "/uploads"] ++ opts
    )

    dir
  end

  defp bucket! do
    previous = Application.fetch_env!(:kiln_cms, KilnCMS.Storage)
    Application.put_env(:kiln_cms, KilnCMS.Storage, adapter: Bucket)
    on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Storage, previous) end)
  end

  defp form!(org) do
    CMS.create_form!(%{name: "Jobs", slug: "sw-#{System.unique_integer([:positive])}"},
      authorize?: false,
      tenant: org.id
    )
  end

  defp entry!(form, data \\ %{}, seed \\ %{}) do
    entry =
      CMS.create_form_submission!(%{form_id: form.id, data: data},
        authorize?: false,
        tenant: form.org_id
      )

    if seed == %{}, do: entry, else: Ash.Seed.update!(entry, seed)
  end

  # A file of `entry` (or of none), stored, its bytes in the private directory.
  defp file!(form, entry, attrs \\ %{}) do
    key = "form-#{Ecto.UUID.generate()}.pdf"
    now = DateTime.utc_now()

    file =
      Ash.Seed.seed!(
        FormFile,
        Map.merge(
          %{
            org_id: form.org_id,
            form_id: form.id,
            form_submission_id: entry && entry.id,
            field_name: "cv",
            filename: "Jane Doe.pdf",
            content_type: "application/pdf",
            byte_size: 5,
            sha256: "abc",
            storage_key: key,
            scanned_at: now,
            stored_at: now,
            attached_at: entry && now
          },
          attrs
        )
      )

    File.write!(path(file), "bytes")
    file
  end

  defp released!(form, attrs \\ %{}),
    do: file!(form, nil, Map.merge(%{attached_at: DateTime.utc_now()}, attrs))

  defp path(file), do: Path.join(Local.private_root(), file.storage_key)
  defp on_disk?(file), do: File.exists?(path(file))
  defp row(file), do: Repo.get_by(FormFile, id: file.id)
  defp run(org), do: FileSweepWorker.run(org.id)
  defp minutes_ago(minutes), do: DateTime.add(DateTime.utc_now(), -minutes, :minute)

  defp job(org), do: [worker: FileSweepWorker, args: %{org_id: org.id, released: true}]

  # The file is still there right after the deletion, and the job that the
  # deletion queued deletes it and its row.
  defp assert_released_then_deleted(file, org) do
    assert %{form_submission_id: nil} = row(file)
    assert_enqueued(job(org))
    assert :ok = perform_job(FileSweepWorker, %{org_id: org.id, released: true})
    refute row(file)
    refute on_disk?(file)
  end

  describe "a file goes with its entry, and only with it," do
    setup %{form: form} do
      kept = file!(form, entry!(form, %{"email" => "kept@example.com"}))
      %{kept: kept}
    end

    test "when an admin deletes the entry", ctx do
      entry = entry!(ctx.form)
      file = file!(ctx.form, entry)
      :ok = CMS.destroy_form_submission!(entry, authorize?: false, tenant: ctx.org.id)

      assert_released_then_deleted(file, ctx.org)
      assert row(ctx.kept) && on_disk?(ctx.kept)
    end

    test "when the nightly spam prune does", ctx do
      entry = entry!(ctx.form, %{}, %{status: :spam, inserted_at: minutes_ago(60 * 24 * 60)})
      file = file!(ctx.form, entry)

      AshOban.run_trigger(entry, :prune_spam, tenant: ctx.org.id)
      Oban.drain_queue(queue: :default, with_scheduled: true)

      assert_released_then_deleted(file, ctx.org)
      assert row(ctx.kept) && on_disk?(ctx.kept)
    end

    test "when the retention prune does", ctx do
      Ash.Seed.update!(ctx.form, %{retention_days: 1})
      file = file!(ctx.form, entry!(ctx.form, %{}, %{inserted_at: minutes_ago(60 * 48)}))

      assert {:ok, 1} =
               CMS.prune_expired_form_submissions(ctx.form.id,
                 actor: SystemActor.new(:form_retention),
                 tenant: ctx.org.id
               )

      assert_released_then_deleted(file, ctx.org)
      assert row(ctx.kept) && on_disk?(ctx.kept)
    end

    test "when an address is erased", ctx do
      file = file!(ctx.form, entry!(ctx.form, %{"email" => "gone@example.com"}))

      assert {:ok, 1} =
               CMS.erase_form_submissions_by_email("gone@example.com",
                 authorize?: false,
                 tenant: ctx.org.id
               )

      assert_released_then_deleted(file, ctx.org)
      assert row(ctx.kept) && on_disk?(ctx.kept)
    end

    test "when its form is deleted", ctx do
      form = form!(ctx.org)
      file = file!(form, entry!(form))
      :ok = CMS.destroy_form!(form, authorize?: false, tenant: ctx.org.id)

      assert %{form_id: nil} = row(file)
      assert_released_then_deleted(file, ctx.org)
      assert row(ctx.kept) && on_disk?(ctx.kept)
    end

    test "and a deletion that left no file queues nothing", ctx do
      entry = entry!(ctx.form)
      :ok = CMS.destroy_form_submission!(entry, authorize?: false, tenant: ctx.org.id)
      refute_enqueued(job(ctx.org))
    end

    test "nor does one that is rolled back", ctx do
      entry = entry!(ctx.form)
      file = file!(ctx.form, entry)

      Repo.transaction(fn ->
        CMS.destroy_form_submission!(entry, authorize?: false, tenant: ctx.org.id)
        Repo.rollback(:no)
      end)

      refute_enqueued(job(ctx.org))
      assert row(file).form_submission_id == entry.id
    end
  end

  describe "an upload without an entry" do
    test "is kept for an hour, and deleted after", %{org: org, form: form} do
      fresh =
        file!(form, nil, %{inserted_at: minutes_ago(FormFile.abandoned_after_minutes() - 5)})

      old = file!(form, nil, %{inserted_at: minutes_ago(FormFile.abandoned_after_minutes() + 5)})

      assert %{deleted: 1, failed: 0, kept: 0} = run(org)
      assert row(fresh) && on_disk?(fresh)
      refute row(old) || on_disk?(old)
    end

    test "whose file was never stored loses only its row", %{org: org, form: form} do
      file = file!(form, nil, %{inserted_at: minutes_ago(90), stored_at: nil})
      File.rm!(path(file))
      other = file!(form, entry!(form))

      # Nothing older in the directory: it may be a mount point.
      assert %{deleted: 0, kept: 1} = run(org)

      File.touch!(path(other), DateTime.to_unix(minutes_ago(120)))
      assert %{deleted: 1, kept: 0} = run(org)
      refute row(file)
    end

    test "but not in another bucket", %{org: org, form: form, tmp_dir: tmp} do
      bucket!()
      Marker.seen(file!(form, entry!(form)))
      file = file!(form, nil, %{inserted_at: minutes_ago(90), stored_at: nil})
      private!(tmp, "wrong-bucket")
      assert %{deleted: 0, kept: 1} = run(org)
      assert row(file)
    end
  end

  test "a claimed file can't be attached, and an attached one can't be claimed", ctx do
    opts = [actor: FileSweepWorker.system(), tenant: ctx.org.id]
    forms = [actor: KilnCMS.Forms.system(), tenant: ctx.org.id]
    entry = entry!(ctx.form)

    old = file!(ctx.form, nil, %{inserted_at: minutes_ago(90)})
    {:ok, claimed} = CMS.claim_form_file(old, opts)
    assert claimed.filename == "deleted"
    assert {:error, _} = CMS.attach_form_file(old, ctx.form.id, entry.id, forms)

    other = file!(ctx.form, nil, %{inserted_at: minutes_ago(90)})
    {:ok, _} = CMS.attach_form_file(other, ctx.form.id, entry.id, forms)
    # The sweep read it before it was attached.
    assert {:error, _} = CMS.claim_form_file(other, opts)
    assert {:error, _} = CMS.start_form_file_delete(other, opts)
    assert {:error, _} = CMS.remove_form_file(other, opts)
    assert %{deleted: 1} = run(ctx.org)
    assert row(other) && on_disk?(other)
  end

  test "sweeps every site by the hour, and one site for its own job", ctx do
    other = org("sweep-other")
    here = released!(ctx.form)
    there = released!(form!(other))

    assert :ok = perform_job(FileSweepWorker, %{org_id: ctx.org.id})
    refute row(here)
    assert row(there) && on_disk?(there)

    # The hourly run: one job for each site that has any.
    assert :ok = perform_job(FileSweepWorker, %{})
    assert_enqueued(worker: FileSweepWorker, args: %{org_id: other.id})
    refute_enqueued(worker: FileSweepWorker, args: %{org_id: ctx.org.id})
    assert %{deleted: 1} = run(other)
    refute row(there) || on_disk?(there)
  end

  describe "a store that fails" do
    test "keeps the row, and the next run deletes both", %{org: org, form: form} do
      file = released!(form)
      HookedStorage.install(%{delete_private: {:error, :eio}})

      log =
        capture_log(fn ->
          assert {:error, _retry} = perform_job(FileSweepWorker, %{org_id: org.id})
        end)

      assert row(file) && on_disk?(file)
      assert log =~ file.id
      refute log =~ file.storage_key
      refute log =~ "Jane Doe"

      HookedStorage.install(%{})
      assert :ok = perform_job(FileSweepWorker, %{org_id: org.id})
      refute row(file) || on_disk?(file)
    end

    test "after it deleted the file: the row goes with the next run", %{org: org, form: form} do
      file = released!(form)

      HookedStorage.install(%{
        delete_private:
          {:before,
           fn key ->
             File.rm!(Path.join(Local.private_root(), key))
             {:error, :timeout}
           end}
      })

      assert %{failed: 1} = run(org)
      assert row(file).delete_started_at
      Application.put_env(:kiln_cms, KilnCMS.Storage, adapter: Bucket)
      # Marked only now, after the file was stored.
      Marker.seen(file!(form, entry!(form)))
      assert %{deleted: 1, kept: 0} = run(org)
      refute row(file)
    end

    test "to delete it, and is then another store: the row is kept", ctx do
      bucket!()
      Marker.seen(file!(ctx.form, entry!(ctx.form)))
      file = released!(ctx.form)

      Repo.query!("UPDATE form_files SET delete_started_at = now() WHERE id = $1", [
        Ecto.UUID.dump!(file.id)
      ])

      private!(ctx.tmp_dir, "wrong-bucket")
      assert %{deleted: 0, kept: 1} = run(ctx.org)
      assert row(file)
    end

    test "is tried again by the job's retry, not by the next deletion's job", ctx do
      file = released!(ctx.form)
      HookedStorage.install(%{delete_private: {:error, :eio}})
      args = %{org_id: ctx.org.id, released: true}
      assert {:error, _retry} = perform_job(FileSweepWorker, args)

      HookedStorage.install(%{})
      assert :ok = perform_job(FileSweepWorker, args)
      assert row(file)
      assert :ok = perform_job(FileSweepWorker, args, attempt: 2)
      refute row(file) || on_disk?(file)
    end

    test "is left alone after three files, and asked first about others next time", ctx do
      files = for _ <- 1..5, do: released!(ctx.form)
      asked = :counters.new(1, [])

      HookedStorage.install(%{
        fetch_private_range:
          {:before,
           fn _key ->
             :counters.add(asked, 1, 1)
             {:error, :econnrefused}
           end}
      })

      assert %{deleted: 0, failed: 3} = run(ctx.org)
      assert :counters.get(asked, 1) == 3
      assert Enum.all?(files, &on_disk?/1)

      claimed = for file <- files, row(file).sweep_claimed_at, do: file.id
      assert length(claimed) == 3

      {:ok, due} =
        CMS.list_due_form_files(DateTime.utc_now(), 5, %{},
          actor: FileSweepWorker.system(),
          tenant: ctx.org.id
        )

      assert due |> Enum.take(2) |> Enum.all?(&(&1.id not in claimed))
    end

    # The store reads, so every probe says the file is there: that must not
    # clear the count of deletes it refused.
    test "to delete, though it has the files, is left alone after three", ctx do
      files = for _ <- 1..5, do: released!(ctx.form)
      tried = :counters.new(1, [])

      HookedStorage.install(%{
        delete_private:
          {:before,
           fn _key ->
             :counters.add(tried, 1, 1)
             {:error, :eacces}
           end}
      })

      assert %{deleted: 0, failed: 3} = run(ctx.org)
      assert :counters.get(tried, 1) == 3
      assert Enum.all?(files, &(row(&1) && on_disk?(&1)))
      assert length(for file <- files, row(file).sweep_claimed_at, do: file) == 3

      # The next run starts counting again.
      assert %{deleted: 0, failed: 3} = run(ctx.org)
      assert :counters.get(tried, 1) == 6
    end

    test "to delete twice, then deletes one, is counted from nothing again", ctx do
      files = for _ <- 1..7, do: released!(ctx.form)
      tried = :counters.new(1, [])

      # Refused, refused, deleted, then refused for good.
      HookedStorage.install(%{
        delete_private:
          {:before,
           fn _key ->
             :counters.add(tried, 1, 1)
             if :counters.get(tried, 1) == 3, do: :ok, else: {:error, :eacces}
           end}
      })

      assert %{deleted: 1, failed: 5} = run(ctx.org)
      # Two, the one that worked, and three more: the seventh file is not tried.
      assert :counters.get(tried, 1) == 6
      assert Enum.count(files, &row/1) == 6
    end
  end

  describe "a file that isn't there" do
    test "keeps its row while the bucket setting names another bucket", ctx do
      bucket!()
      first = file!(ctx.form, entry!(ctx.form))
      Marker.seen(first)
      file = released!(ctx.form, %{inserted_at: DateTime.add(DateTime.utc_now(), 1, :second)})

      right = Local.private_root()
      private!(ctx.tmp_dir, "wrong-bucket")

      log =
        capture_log(fn -> assert %{deleted: 0, failed: 0, kept: 1} = run(ctx.org) end)

      assert log =~ "neither is the marker"
      assert row(file)

      private!(ctx.tmp_dir, Path.basename(right))
      assert %{deleted: 1, kept: 0} = run(ctx.org)
      refute row(file) || on_disk?(file)
    end

    test "takes its row with it in the bucket Kiln knows", ctx do
      bucket!()
      Marker.seen(file!(ctx.form, entry!(ctx.form)))
      later = %{inserted_at: DateTime.add(DateTime.utc_now(), 1, :second)}
      file = released!(ctx.form, later)
      File.rm!(path(file))

      assert %{deleted: 1, kept: 0} = run(ctx.org)
      refute row(file)
    end

    test "keeps its row in a bucket with no marker, or one marked later", ctx do
      bucket!()
      file = released!(ctx.form)
      File.rm!(path(file))
      assert %{deleted: 0, kept: 1} = run(ctx.org)

      Marker.seen(file!(ctx.form, entry!(ctx.form)))
      assert %{deleted: 0, kept: 1} = run(ctx.org)
      assert row(file)
    end

    test "in a plain directory keeps its row, unless a reason is on record", ctx do
      file = released!(ctx.form)
      File.rm!(path(file))
      other = file!(ctx.form, entry!(ctx.form))
      File.touch!(path(other), DateTime.to_unix(minutes_ago(120)))
      assert %{deleted: 0, kept: 1} = run(ctx.org)
      assert row(file)
    end

    test "in the release's own directory goes by an older file there", ctx do
      # Its own only in name: the setting equals the default.
      default = Application.app_dir(:kiln_cms, "priv/private_uploads")
      File.mkdir_p!(default)
      Application.put_env(:kiln_cms, Local, root: Path.join(ctx.tmp_dir, "public"))
      older = Path.join(default, "sweep-test-older")
      File.write!(older, "x")
      File.touch!(older, DateTime.to_unix(minutes_ago(120)))
      on_exit(fn -> File.rm(older) end)

      file = released!(ctx.form)
      File.rm!(path(file))
      assert %{deleted: 1, kept: 0} = run(ctx.org)
      refute row(file)
    end

    test "stops its store for the run after 25 of them", ctx do
      bucket!()
      for _ <- 1..27, do: ctx.form |> released!() |> path() |> File.rm!()
      assert %{deleted: 0, kept: 25} = run(ctx.org)
    end

    test "keeps its row while the volume isn't mounted", ctx do
      file = released!(ctx.form)
      private!(ctx.tmp_dir, "bare-mount-point")
      assert %{deleted: 0} = run(ctx.org)
      assert row(file)
    end
  end
end
