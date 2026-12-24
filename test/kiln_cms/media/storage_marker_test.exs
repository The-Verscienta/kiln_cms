defmodule KilnCMS.Media.StorageMarkerTest do
  @moduledoc """
  The markers that tell the store Kiln put its files in from another one
  (#4024, #4021): a Local volume that isn't mounted, and a private bucket
  setting that names another bucket.

  A test can't mount a volume. `mount_point!/1` renames the directory to
  `<dir>_volume` and leaves an empty one, and the `:on_volume?` setting says
  that a directory with such a twin is not on a volume.
  """
  # async: false: the storage adapter and its roots are VM-global.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias KilnCMS.{CMS, Media, Release, Repo, Storage}
  alias KilnCMS.CMS.{MediaItem, StorageMarker}
  alias KilnCMS.Media.{DeriveSweepWorker, Ingest, QuarantineReaper, StoreProbe}
  alias KilnCMS.Storage.{Local, LocalVolume, Marker}

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
       )

  defmodule Bucket do
    @moduledoc false
    # Private directories as buckets: a missing file is S3's `NoSuchKey`.
    alias KilnCMS.Storage.Local

    defdelegate store(key, path), to: Local
    defdelegate store_private(key, path), to: Local
    defdelegate fetch(key), to: Local
    defdelegate fetch_range(key, first, last), to: Local
    defdelegate delete(key), to: Local
    defdelegate delete_private(key), to: Local
    defdelegate url(key), to: Local
    defdelegate private_available?, to: Local

    def fetch_private(key) do
      case Application.get_env(:kiln_cms, __MODULE__) do
        nil -> key |> Local.fetch_private() |> answer()
        fun when is_function(fun) -> fun.() && key |> Local.fetch_private() |> answer()
        status -> {:error, {:http_error, status, %{body: ""}}}
      end
    end

    def fetch_private_range(key, first, last) do
      with pid when is_pid(pid) <- Process.whereis(:bucket_probes), do: send(pid, {:probe, key})
      key |> Local.fetch_private_range(first, last) |> answer()
    end

    defp answer({:error, :enoent}),
      do: {:error, {:http_error, 404, %{body: "<Code>NoSuchKey</Code>"}}}

    defp answer(other), do: other
  end

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_marker_#{System.unique_integer([:positive])}")
    root = Path.join(base, "public")
    private_root = Path.join(base, "private")
    for dir <- [root, private_root], do: File.mkdir_p!(dir)
    previous = Application.fetch_env(:kiln_cms, Local)
    roots!(root, private_root)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:kiln_cms, Local, value)
        :error -> Application.delete_env(:kiln_cms, Local)
      end

      File.rm_rf!(base)
    end)

    %{base: base, root: root, private_root: private_root}
  end

  defp roots!(root, private_root) do
    Application.put_env(:kiln_cms, Local,
      root: root,
      private_root: private_root,
      base_url: "/uploads",
      on_volume?: &(not File.exists?(&1 <> "_volume"))
    )
  end

  defp mount_point!(dir) do
    File.rename!(dir, dir <> "_volume")
    File.mkdir_p!(dir)
  end

  defp mount!(dir) do
    File.rm_rf!(dir)
    File.rename!(dir <> "_volume", dir)
  end

  defp hours_ago(hours), do: DateTime.add(DateTime.utc_now(), -hours, :hour)
  defp reload(item), do: Ash.get!(MediaItem, item.id, authorize?: false, tenant: item.org_id)
  defp stored?(item), do: match?({:ok, _}, Ash.get(MediaItem, item.id, authorize?: false))

  # An item uploaded `hours` ago, its file in the directory its row names.
  defp item!(hours, attrs \\ %{}) do
    key = Storage.generate_key_with_ext(".mp4")

    item =
      Ash.Seed.seed!(
        MediaItem,
        Map.merge(
          %{
            filename: "clip.mp4",
            content_type: "video/mp4",
            byte_size: 5,
            storage_key: key,
            url: Storage.url(key),
            org_id: KilnCMS.Accounts.default_org_id(),
            inserted_at: hours_ago(hours)
          },
          attrs
        )
      )

    copy = if Media.private_original?(item), do: :private, else: :public
    File.write!(Path.join(Local.dir(copy), key), "bytes")
    item
  end

  defp held!(hours, attrs \\ %{}), do: item!(hours, Map.merge(%{quarantined: true}, attrs))
  defp gated!(hours), do: item!(hours, %{audience: :member})
  defp drop_file!(item), do: File.rm!(Path.join(Local.private_root(), item.storage_key))

  defp marked!(copy) do
    assert LocalVolume.establish(copy) == :marked
    marker(copy)
  end

  defp marker(copy, store \\ inspect(Local)),
    do: CMS.get_storage_marker!(store, copy, actor: Media.system())

  # As if the marker had been recorded `hours` ago.
  defp marked_since!(row, hours),
    do: Repo.query!("UPDATE storage_markers SET updated_at = $1", [hours_ago(hours)]) && row

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "marker-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp upload(name, bytes) do
    path = Path.join(System.tmp_dir!(), "#{System.unique_integer([:positive])}-#{name}")
    File.write!(path, bytes)
    on_exit(fn -> File.rm(path) end)
    with_log(fn -> Ingest.store_file(path, name, actor: admin()) end)
  end

  defp rows, do: Repo.aggregate("media_items", :count)
  defp reap, do: with_log(fn -> QuarantineReaper.run() end)

  describe "marking a volume" do
    test "takes most of the oldest and of the newest files the library expects", ctx do
      assert LocalVolume.establish(:public) == :unmarked

      item = item!(48)
      assert LocalVolume.status(:public) == :unmarked
      row = marked!(:public)
      assert File.read!(Path.join(ctx.root, ".kiln-volume")) == row.marker
      assert LocalVolume.status(:public) == :marked
      assert reload(item).storage_key in File.ls!(ctx.root)
    end

    test "not a directory with only the old files, or only the new ones", ctx do
      old = for n <- 1..6, do: item!(1000 + n)
      new = for n <- 1..6, do: item!(n)

      for missing <- [new, old] do
        for item <- missing, do: File.rm!(Path.join(ctx.root, item.storage_key))
        assert LocalVolume.establish(:public) == :unmarked
        for item <- missing, do: File.write!(Path.join(ctx.root, item.storage_key), "x")
      end

      assert marker(:public) == nil
      assert LocalVolume.establish(:public) == :marked
    end

    test "never a plain directory, nor the release's own", ctx do
      item!(48)
      File.mkdir_p!(ctx.root <> "_volume")
      assert LocalVolume.establish(:public) == :unmarked

      Application.put_env(:kiln_cms, Local, on_volume?: fn _dir -> true end)
      assert LocalVolume.establish(:public) == :unmarked
      assert marker(:public) == nil
      refute File.exists?(Path.join(Local.root(), ".kiln-volume"))
    end

    test "with no file expected, takes the volume that holds the marked directory" do
      assert LocalVolume.establish(:private) == :unmarked
      item!(48)
      marked!(:public)
      assert LocalVolume.establish(:private) == :marked
    end

    test "counts the files of form entries too, all private (part of #2263)", ctx do
      form = CMS.create_form!(%{name: "F", slug: "marker-files"}, authorize?: false)
      entry = CMS.create_form_submission!(%{form_id: form.id, data: %{}}, authorize?: false)

      seed = fn key, entry_id ->
        Ash.Seed.seed!(KilnCMS.CMS.FormFile, %{
          org_id: form.org_id,
          form_id: form.id,
          form_submission_id: entry_id,
          field_name: key,
          filename: "cv.pdf",
          content_type: "application/pdf",
          byte_size: 1,
          sha256: "abc",
          storage_key: key,
          scanned_at: DateTime.utc_now()
        })
      end

      # No entry has it: it may never have been stored, and says nothing.
      seed.("form-loose.pdf", nil)
      seed.("form-kept.pdf", entry.id)
      assert LocalVolume.establish(:private) == :unmarked

      File.write!(Path.join(ctx.private_root, "form-kept.pdf"), "x")
      assert LocalVolume.establish(:private) == :marked
    end

    test "writes nothing inside a transaction", ctx do
      item!(48)
      Repo.transaction(fn -> assert LocalVolume.establish(:public) == :unmarked end)
      assert marker(:public) == nil

      marked!(:public)
      File.rm!(Path.join(ctx.root, ".kiln-volume"))
      Repo.transaction(fn -> assert LocalVolume.status(:public) == :marked end)
      refute File.exists?(Path.join(ctx.root, ".kiln-volume"))
    end

    test "is done by the sweep, which also says when a volume is away", ctx do
      item!(48)
      DeriveSweepWorker.run()
      assert marker(:public)

      mount_point!(ctx.root)
      assert capture_log(fn -> DeriveSweepWorker.run() end) =~ "trust_media_storage(:public)"
    end

    test "a second node settles on the id that is in the file", ctx do
      item!(48)
      File.write!(Path.join(ctx.root, ".kiln-volume"), id = Ecto.UUID.generate())
      assert marked!(:public).marker == id
      File.write!(Path.join(ctx.root, ".kiln-volume"), "garbage")
      assert LocalVolume.status(:public) == :marked
      assert marker(:public).marker == File.read!(Path.join(ctx.root, ".kiln-volume"))
      assert Enum.filter(File.ls!(ctx.root), &(&1 =~ ~r/\A\.kiln-volume/)) == [".kiln-volume"]
    end
  end

  describe "a marked volume that is away" do
    test "refuses an image, leaving no file and no row, until it is back", ctx do
      item!(48)
      marked!(:public)
      mount_point!(ctx.root)
      # From an outage before the marker.
      File.write!(Path.join(ctx.root, "stray.png"), "x")
      before = rows()

      assert {{:error, :storage_failed}, log} = upload("a.png", @png)
      assert log =~ "bin/kiln_cms rpc 'KilnCMS.Release.trust_media_storage(:public)'"
      assert File.ls!(ctx.root) == ["stray.png"]
      assert rows() == before

      # The strip's own check, with a file in the directory (#4020 took one for
      # the volume).
      assert {:error, :public_volume_away} = StoreProbe.public_dir_ready(held!(48))
      assert Storage.missing(:enoent, nil, :public) == :store

      mount!(ctx.root)
      assert {{:ok, _item}, _log} = upload("a.png", @png)
    end

    test "isn't proven by old files under its mount point", ctx do
      old = for n <- 1..6, do: item!(1000 + n)
      for n <- 1..6, do: item!(n)
      marked!(:public)
      mount_point!(ctx.root)
      for item <- old, do: File.write!(Path.join(ctx.root, item.storage_key), "x")
      assert LocalVolume.status(:public) == :away
    end

    test "refuses a held upload", ctx do
      gated!(48)
      marked!(:private)
      mount_point!(ctx.private_root)

      capture_log(fn ->
        assert {:error, :volume_away} = Storage.store_private("a.mp4", "/dev/null")
      end)

      assert File.ls!(ctx.private_root) == []
    end

    test "keeps the public file of an item being restricted", ctx do
      gated!(48)
      item = item!(1)
      marked!(:private)
      mount_point!(ctx.private_root)

      capture_log(fn ->
        assert {:error, error} =
                 CMS.update_media_item(item, %{audience: :member}, authorize?: false)

        assert Exception.message(error) =~ "the private media directory isn't the volume"
      end)

      assert reload(item).audience == :public
      assert File.exists?(Path.join(ctx.root, item.storage_key))
      assert File.ls!(ctx.private_root) == []

      mount!(ctx.private_root)
      assert {:ok, _} = CMS.update_media_item(item, %{audience: :member}, authorize?: false)
      refute File.exists?(Path.join(ctx.root, item.storage_key))
    end

    # The mount points themselves on another volume, so that each looks like one.
    test "isn't taken for an emptied one while the other directory's files are missing", ctx do
      item!(48)
      gated = gated!(48)
      marked!(:public)
      %{marker: id} = marked!(:private)
      Repo.query!("DELETE FROM media_items WHERE id = $1", [Ecto.UUID.dump!(gated.id)])
      mount_point!(ctx.root)
      mount_point!(ctx.private_root)

      Application.put_env(:kiln_cms, Local,
        root: ctx.root,
        private_root: ctx.private_root,
        base_url: "/uploads",
        on_volume?: fn _dir -> true end
      )

      assert LocalVolume.status(:private) == :away
      assert File.ls!(ctx.private_root) == []

      # Moved together, both markers left behind: the public files prove it.
      mount!(ctx.root)
      File.rm!(Path.join(ctx.root, ".kiln-volume"))
      assert LocalVolume.status(:private) == :marked
      refute marker(:private).marker == id
    end

    test "asks for no strip meanwhile", ctx do
      item!(48)
      held = held!(72)
      marked!(:public)
      mount_point!(ctx.root)

      capture_log(fn -> assert %{strips: 0, stores_skipped: 1} = DeriveSweepWorker.run() end)
      assert reload(held).derive_attempted_at == nil

      mount!(ctx.root)
      assert %{strips: 1, stores_skipped: 0} = DeriveSweepWorker.run()
    end
  end

  describe "a good upload is never refused" do
    test "with no marker, though every older file is lost" do
      for n <- 1..3, do: File.rm!(Path.join(Local.root(), item!(100 + n).storage_key))
      assert LocalVolume.establish(:public) == :unmarked
      assert {{:ok, _item}, _log} = upload("a.png", @png)
    end

    # A platform's volume attached after the first upload, or never.
    test "in a directory that was never a volume, once it is replaced", ctx do
      File.mkdir_p!(ctx.root <> "_volume")
      assert {{:ok, _item}, _log} = upload("a.png", @png)
      capture_log(fn -> DeriveSweepWorker.run() end)
      File.rm_rf!(ctx.root)
      File.rmdir!(ctx.root <> "_volume")
      File.mkdir_p!(ctx.root)
      assert {{:ok, _item}, _log} = upload("b.png", @png)
    end

    test "after a move that left the marker behind, or an emptied library", ctx do
      item = item!(48)
      %{marker: id} = row = marked!(:public)
      marked_since!(row, 100)
      File.rm!(Path.join(ctx.root, ".kiln-volume"))
      assert LocalVolume.status(:public) == :marked
      refute marker(:public).marker == id
      # What was stored before may be elsewhere, so the reaper starts anew.
      assert DateTime.after?(LocalVolume.since(:public), hours_ago(1))

      Repo.query!("DELETE FROM media_items WHERE id = $1", [Ecto.UUID.dump!(item.id)])
      File.rm_rf!(ctx.root)
      File.mkdir_p!(ctx.root)
      assert {{:ok, _item}, _log} = upload("a.png", @png)
    end

    test "when the database can't say" do
      item!(48)
      marked!(:public)

      capture_log(fn ->
        Media.with_actor(nil, fn ->
          assert LocalVolume.status(:public) == :unknown
          assert LocalVolume.writable(:public) == :ok
          # But nothing is deleted on its word.
          assert {:error, :public_volume_away} = StoreProbe.public_dir_ready(held!(1))
          assert Storage.missing(:enoent, nil, :public) == :unclear
        end)
      end)
    end

    test "once an operator takes the directory as it is", ctx do
      item!(48)
      marked!(:public)
      mount_point!(ctx.root)
      assert LocalVolume.status(:public) == :away

      # Not a volume: no marker is expected any more.
      out = capture_io(fn -> assert :ok = Release.run_trust_media_storage(:public, true) end)
      assert out =~ "public media storage"
      assert marker(:public) == nil
      assert {{:ok, _item}, _log} = upload("a.png", @png)
      mount!(ctx.root)
    end

    test "nor once they take an empty volume for the lost one", ctx do
      for n <- 1..3, do: item!(48 + n)
      marked!(:public)
      File.rm_rf!(ctx.root)
      File.mkdir_p!(ctx.root)
      assert LocalVolume.status(:public) == :away

      capture_io(fn -> assert :ok = Release.run_trust_media_storage(:public, true) end)
      assert LocalVolume.status(:public) == :marked
      assert {{:ok, _item}, _log} = upload("a.png", @png)
    end

    test "on a scrubbed clone with no media" do
      item!(48)
      marked!(:public)
      assert KilnCMS.Staging.Scrub.run([]).storage_markers_purged == 1
      File.rm_rf!(Local.root())
      File.mkdir_p!(Local.root())
      assert {{:ok, _item}, _log} = upload("a.png", @png)
    end
  end

  test "the release command refuses a node that isn't serving, and another copy" do
    capture_io(fn ->
      assert {:error, message} = Release.run_trust_media_storage(:public, false)
      assert message =~ "bin/kiln_cms rpc"
      assert {:error, _message} = Release.run_trust_media_storage(:both, true)
    end)
  end

  describe "the reaper, on Local storage" do
    test "takes an upload that is gone from the marked volume, and no older one", ctx do
      gated!(200)
      older = held!(100)
      newer = held!(50)
      marked_since!(marked!(:private), 75)
      for item <- [older, newer], do: drop_file!(item)

      assert {1, log} = reap()
      assert log =~ "its file is gone from the operator's store, private copy"
      assert log =~ "uploaded before Kiln marked this store"
      refute stored?(newer)
      assert stored?(older)
      assert File.exists?(Path.join(ctx.private_root, ".kiln-volume"))
    end

    test "keeps one when the volume's marker couldn't be written", ctx do
      for n <- 1..3, do: gated!(200 + n)
      held = held!(50)
      marked_since!(marked!(:private), 75)
      drop_file!(held)
      File.rm!(Path.join(ctx.private_root, ".kiln-volume"))
      File.chmod!(ctx.private_root, 0o555)
      on_exit(fn -> File.chmod(ctx.private_root, 0o755) end)

      capture_log(fn -> assert LocalVolume.status(:private) == :marked end)
      assert LocalVolume.since(:private) == nil
      assert {0, _log} = reap()
      assert stored?(held)
    end

    test "says that a plain directory never proves a file gone", ctx do
      gated!(200)
      held = held!(72)
      drop_file!(held)
      File.mkdir_p!(ctx.private_root <> "_volume")
      assert {0, log} = reap()
      assert log =~ "is not on a mounted volume"
      assert stored?(held)
    end

    # #4021, item 4.
    test "keeps the uploads of a volume that is away, old files under it or not", ctx do
      old = for n <- 1..6, do: gated!(1000 + n)
      held = for _ <- 1..3, do: held!(72)
      marked_since!(marked!(:private), 500)
      mount_point!(ctx.private_root)

      for item <- old do
        path = Path.join(ctx.private_root, item.storage_key)
        File.write!(path, "x")
        File.touch!(path, System.os_time(:second) - 90 * 24 * 3600)
      end

      assert {0, log} = reap()
      assert log =~ "it did not answer"
      assert Enum.all?(held, &stored?/1)
    end

    test "keeps one while no marker is recorded, whatever lies there", ctx do
      held = held!(72)
      drop_file!(held)
      path = Path.join(ctx.private_root, "other.bin")
      File.write!(path, "x")
      File.touch!(path, System.os_time(:second) - 90 * 24 * 3600)

      assert {0, log} = reap()
      assert log =~ "Kiln has not confirmed yet"
      assert stored?(held)
    end
  end

  describe "the reaper, on a private bucket" do
    setup do
      previous = Application.fetch_env!(:kiln_cms, Storage)
      Application.put_env(:kiln_cms, Storage, adapter: Bucket)

      on_exit(fn ->
        Application.put_env(:kiln_cms, Storage, previous)
        Application.delete_env(:kiln_cms, Bucket)
      end)
    end

    defp bucket!(dir) do
      File.mkdir_p!(dir)
      roots!(Local.root(), dir)
    end

    defp seen!(item) do
      :ok = Marker.seen(item)
      marker(:private, inspect(Bucket))
    end

    test "takes an upload that is gone from the bucket Kiln marked" do
      held = held!(72)
      row = seen!(held)
      assert {:ok, id} = Bucket.fetch_private(Marker.key())
      assert row.marker == id
      # Seen again, the marker stays as it is.
      assert seen!(held).marker == id
      marked_since!(row, 100)
      drop_file!(held)

      assert {1, _log} = reap()
      refute stored?(held)
    end

    test "keeps the uploads when the setting names another bucket, used since or not", ctx do
      held = held!(72)
      marked_since!(seen!(held), 100)
      bucket!(Path.join(ctx.base, "other"))

      assert {0, log} = reap()
      assert log =~ "neither is the marker Kiln left"
      refute log =~ Marker.key()

      # A new upload lands in the wrong bucket, and proves nothing.
      seen!(held!(1))
      assert {:error, _} = Bucket.fetch_private(Marker.key())
      assert {0, _log} = reap()
      assert stored?(held)

      # Moved on purpose: this one is marked, and the old upload still waits.
      capture_io(fn -> assert :ok = Release.run_trust_media_storage(:private, true) end)
      seen!(held!(1))
      assert {:ok, _id} = Bucket.fetch_private(Marker.key())
      assert {0, log} = reap()
      assert log =~ "uploaded before Kiln marked this store"
      assert stored?(held)
    end

    test "keeps an upload made in the wrong bucket, once the setting is right again", ctx do
      marked_since!(seen!(held!(200)), 150)
      bucket!(Path.join(ctx.base, "other"))
      wrong = held!(72)
      seen!(wrong)
      bucket!(ctx.private_root)

      assert {0, log} = reap()
      assert log =~ "uploaded before Kiln marked this store"
      assert stored?(wrong)
    end

    # What S3 says for a missing object without `s3:ListBucket`, and an outage.
    test "keeps it too when the wrong bucket refused to show its marker", ctx do
      for status <- [403, 500] do
        row = seen!(held!(200))
        marked_since!(row, 150)
        bucket!(Path.join(ctx.base, "other-#{status}"))
        wrong = held!(72)
        Application.put_env(:kiln_cms, Bucket, status)
        assert seen!(wrong).marker == row.marker
        Application.delete_env(:kiln_cms, Bucket)
        bucket!(ctx.private_root)

        assert {0, log} = reap()
        assert log =~ "uploaded before Kiln marked this store"
        assert stored?(wrong)
      end
    end

    test "keeps an upload whose file is back before the purge" do
      held = held!(72)
      marked_since!(seen!(held), 100)
      path = Path.join(Local.private_root(), held.storage_key)
      File.rm!(path)
      Application.put_env(:kiln_cms, Bucket, fn -> File.write!(path, "bytes") == :ok end)

      assert {0, _log} = reap()
      assert stored?(held)
      assert File.exists?(path)
    end

    test "keeps them while nothing is recorded, and when the store won't say" do
      held = held!(72)
      drop_file!(held)
      assert {0, log} = reap()
      assert log =~ "Kiln has not confirmed yet"

      marked_since!(seen!(held!(1)), 100)

      for status <- [403, 404, 500] do
        Application.put_env(:kiln_cms, Bucket, status)
        assert {0, log} = reap()
        assert log =~ "would not say whether it is the one Kiln knows"
      end

      assert stored?(held)
    end

    test "writes no marker unless the bucket says there is none, and keeps one it has", ctx do
      held = held!(72)

      for status <- [403, 404, 500] do
        Application.put_env(:kiln_cms, Bucket, status)
        assert seen!(held) == nil
      end

      Application.delete_env(:kiln_cms, Bucket)
      refute File.exists?(Path.join(ctx.private_root, Marker.key()))
      File.write!(Path.join(ctx.private_root, Marker.key()), id = Ecto.UUID.generate())
      assert seen!(held).marker == id
    end

    test "a strip that read its upload marks the bucket", ctx do
      held = held!(72)
      {:ok, _} = Oban.insert(Ingest.strip_job(held))
      capture_log(fn -> assert %{success: 1} = Oban.drain_queue(queue: :media) end)
      assert marker(:private, inspect(Bucket))
      assert File.exists?(Path.join(ctx.private_root, Marker.key()))
    end

    test "asks about a store's uploads in chunks, and takes each that is gone" do
      Process.register(self(), :bucket_probes)
      held = for _ <- 1..25, do: held!(72)
      marked_since!(seen!(hd(held)), 100)
      {gone, there} = Enum.split(held, 12)
      Enum.each(gone, &drop_file!/1)

      # Released while the others were asked about.
      released = hd(gone)
      CMS.release_media_quarantine!(released, %{}, actor: Media.system(), tenant: released.org_id)

      assert {11, _log} = reap()
      assert Enum.all?([released | there], &stored?/1)
      for item <- there, key = item.storage_key, do: assert_received({:probe, ^key})
    end
  end

  test "the reaper runs apart from uploads, with a time limit" do
    assert QuarantineReaper.__opts__()[:queue] == :media_maintenance
    assert QuarantineReaper.timeout(%Oban.Job{}) == :timer.minutes(45)
  end

  test "nobody but the media pipeline reads or writes a marker, an admin included" do
    item!(48)
    row = marked!(:public)
    id = Ecto.UUID.generate()

    for actor <- [nil, admin(), KilnCMS.SystemActor.new(:media_transforms)] do
      opts = [actor: actor]

      for result <- [
            CMS.get_storage_marker(row.store, :public, [authorize_with: :error] ++ opts),
            CMS.record_storage_marker(row.store, :public, id, opts),
            CMS.establish_storage_marker("other", :public, id, opts),
            CMS.forget_storage_marker(row, opts)
          ] do
        assert {:error, %Ash.Error.Forbidden{}} = result
      end
    end

    assert [%{marker: marker}] = Repo.all(StorageMarker)
    assert marker == row.marker
  end
end
