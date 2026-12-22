defmodule KilnCMS.Media.DerivedFilesRaceTest do
  @moduledoc """
  The media pipeline's write-back and an editor's gate on one item at the same
  moment. Whichever holds the row first, the other waits for it and decides
  from what it committed: the item ends gated, listing no poster, with no file
  left in public storage.

  On real connections outside the sandbox, where a row lock makes something
  wait (`KilnCMS.Test.FieldSyncRace`).
  """
  # async: false — committed rows, and the storage roots are app env.
  use ExUnit.Case, async: false

  import KilnCMS.Test.FieldSyncRace

  alias KilnCMS.CMS
  alias KilnCMS.CMS.MediaItem
  alias KilnCMS.Media
  alias KilnCMS.Media.{Derivation, VariantFiles, VariantWorker}
  alias KilnCMS.Repo
  alias KilnCMS.Storage
  alias KilnCMS.Test.HookedStorage

  @moduletag :capture_log

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_derived_race_#{System.unique_integer([:positive])}")
    root = Path.join(base, "public")
    private_root = Path.join(base, "private")
    File.mkdir_p!(root)

    Application.put_env(:kiln_cms, Storage.Local,
      root: root,
      private_root: private_root,
      base_url: "/uploads"
    )

    on_exit(fn ->
      File.rm_rf!(base)
      Application.delete_env(:kiln_cms, Storage.Local)
    end)

    opts = setup_org()
    key = put!(base, "clip.mp4")

    item =
      unboxed(fn ->
        CMS.create_media_item!(
          %{
            filename: "clip.mp4",
            content_type: "video/mp4",
            storage_key: key,
            url: Storage.url(key)
          },
          opts
        )
      end)

    poster_key = put!(base, "poster.jpg")
    poster = %{"poster" => %{"key" => poster_key, "url" => Storage.url(poster_key)}}

    %{opts: opts, root: root, private_root: private_root, item: item, poster: poster}
  end

  defp put!(base, name) do
    src = Path.join(base, "src-#{System.unique_integer([:positive])}")
    File.write!(src, "bytes")
    key = Storage.generate_key(name)
    {:ok, ^key} = Storage.store(key, src)
    key
  end

  # The surrounding transaction is the point here, so the warning that the
  # action's `after_transaction` hooks run inside one is not.
  @in_transaction %{warn_on_transaction_hooks?: false}

  defp gate(item, opts) do
    CMS.update_media_item(
      item,
      %{audience: :member},
      Keyword.put(opts, :context, @in_transaction)
    )
  end

  # What the A/V worker does with a frame it stored.
  defp write_back(item, %{"poster" => entry} = poster) do
    VariantFiles.record(item, poster, fn ->
      CMS.record_media_poster(item, entry,
        actor: Media.system(),
        tenant: item.org_id,
        context: @in_transaction
      )
    end)
  end

  defp assert_nothing_public(item, root) do
    assert %{audience: :member, url: nil, variants: variants} = row!(item)
    assert variants == %{}
    assert files(root) == []
  end

  defp row!(item),
    do: unboxed(fn -> Ash.get!(MediaItem, item.id, authorize?: false, tenant: item.org_id) end)

  defp files(root), do: root |> Path.join("**") |> Path.wildcard() |> Enum.reject(&File.dir?/1)

  test "the poster is recorded first, and the gate waits for it", %{
    opts: opts,
    root: root,
    item: item,
    poster: poster
  } do
    job = open(fn -> write_back(item, poster) end)
    gate = waiting(fn -> gate(item, opts) end)

    assert {:ok, {:ok, _}} = finish(job)
    assert {:ok, _} = Task.await(gate, 10_000)

    assert_nothing_public(item, root)
  end

  test "the gate is first, and the poster's write waits for it", %{
    opts: opts,
    root: root,
    item: item,
    poster: poster
  } do
    gate = open(fn -> gate(item, opts) end)
    job = waiting(fn -> write_back(item, poster) end)

    assert {:ok, {:ok, _}} = finish(gate)
    # Refused: the row it waited for is no longer public.
    assert {:error, error} = Task.await(job, 10_000)
    assert Derivation.stale?(error)

    assert_nothing_public(item, root)
  end

  # The copy is made before the row is locked, so another gate can commit in
  # between: this one drops its copy and says so.
  test "a gate whose file was moved while it copied is refused, and keeps no copy", %{
    opts: opts,
    root: root,
    private_root: private_root,
    item: item
  } do
    # The first to store privately is the outer gate; the inner one runs
    # straight through, on a connection of its own.
    first = :counters.new(1, [])

    HookedStorage.install(%{
      store_private: fn ->
        :counters.add(first, 1, 1)

        if :counters.get(first, 1) == 1 do
          assert {:ok, _} =
                   Task.await(Task.async(fn -> unboxed(fn -> gate(item, opts) end) end), 10_000)
        end
      end
    })

    assert {:error, error} = unboxed(fn -> gate(item, opts) end)
    assert Exception.message(error) =~ "moved meanwhile"

    row = row!(item)
    assert row.audience == :member
    assert files(private_root) == [Path.join(private_root, row.storage_key)]
    assert files(root) |> Enum.reject(&(Path.extname(&1) == ".jpg")) == []
  end

  # The job's write gives up waiting for the row, and fails. The row is free
  # again by the time the job looks at what it lists.
  test "a job whose write fails is retried, and leaves none of the files it stored", %{
    opts: opts,
    root: root
  } do
    {:ok, image} = Image.new(900, 600, color: [200, 30, 30])
    src = Path.join(root, "src.png")
    Image.write!(image, src)
    key = Storage.generate_key("photo.png")
    {:ok, ^key} = Storage.store(key, src)
    File.rm!(src)
    before = files(root)

    item =
      unboxed(fn ->
        CMS.create_media_item!(
          %{
            filename: "photo.png",
            content_type: "image/png",
            storage_key: key,
            url: Storage.url(key)
          },
          opts
        )
      end)

    HookedStorage.install(%{
      store: fn ->
        unless Process.put(:hook_ran, true) do
          Repo.query!("SET lock_timeout = '200ms'")
          Process.put(:blocker, block(item))
        end
      end
    })

    handler = "derived-files-race-#{System.unique_integer([:positive])}"
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach(
        handler,
        [:kiln_cms, :repo, :query],
        fn _event, _measurements, %{result: result}, _config ->
          with {:error, _} <- result,
               {_, _, _} = blocker <- Process.delete(:blocker),
               do: release(blocker)
        end,
        nil
      )

    unboxed(fn ->
      try do
        assert {:error, error} =
                 VariantWorker.perform(%Oban.Job{
                   args: %{"media_item_id" => item.id, "org_id" => item.org_id}
                 })

        assert Exception.message(error) =~ "lock timeout"
      after
        Repo.query!("RESET lock_timeout")
      end
    end)

    assert row!(item).variants == %{}
    assert Enum.sort(files(root)) == Enum.sort(before)
  end
end
