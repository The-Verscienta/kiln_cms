defmodule KilnCMS.StorageErrorSinksTest do
  @moduledoc """
  An S3 store answers a failure with a response, whose body and headers are the
  store's (`{:http_error, status, response}`). What logs or keeps such an error
  takes its status alone, through `KilnCMS.Storage.strip_error/1`.

  The deferred strip's own are in `KilnCMS.Media.AVQuarantineTest`, a purge's in
  `KilnCMSWeb.MediaLiveTest`, and a multipart upload's in
  `KilnCMS.Storage.S3Test`.
  """
  # async: false — the storage adapter and its directories are in the app env.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog

  alias KilnCMS.{CMS, Storage}
  alias KilnCMS.Governance.Witness

  alias KilnCMS.Media.{
    AVWorker,
    Derivatives,
    ImageTransform,
    QuarantineReaper,
    StagedUploadCleanup,
    Transform,
    VariantWorker
  }

  alias KilnCMS.Test.HookedStorage

  @sentinel "S3NTINEL"
  @answer {:http_error, 403,
           %{status_code: 403, body: "<Error>#{@sentinel}</Error>", headers: [{"x", @sentinel}]}}

  setup do
    root = Path.join(System.tmp_dir!(), "kiln_sinks_#{System.unique_integer([:positive])}")
    private_root = root <> "_private"
    File.mkdir_p!(root)
    File.mkdir_p!(private_root)

    Application.put_env(:kiln_cms, KilnCMS.Storage.Local,
      root: root,
      private_root: private_root,
      base_url: "/uploads"
    )

    # As in production: at `:debug` Ecto logs every query's parameters.
    level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      Logger.configure(level: level)
      File.rm_rf!(root)
      File.rm_rf!(private_root)
      Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
    end)
  end

  defp stored(ext, write) do
    src = Path.join(System.tmp_dir!(), "sinks-#{System.unique_integer([:positive])}#{ext}")
    write.(src)
    key = Storage.generate_key("file#{ext}")
    {:ok, ^key} = Storage.store(key, src)
    File.rm(src)
    key
  end

  defp item!(ext, content_type, write, attrs \\ %{}) do
    key = stored(ext, write)

    Ash.Seed.seed!(
      CMS.MediaItem,
      Map.merge(
        %{
          filename: "file#{ext}",
          content_type: content_type,
          url: Storage.url(key),
          storage_key: key
        },
        attrs
      )
    )
  end

  defp image! do
    write = fn path ->
      {:ok, image} = Image.new(1200, 800, color: :green)
      {:ok, _} = Image.write(image, path)
    end

    item!(".png", "image/png", write, %{width: 1200, height: 800})
  end

  defp file!(ext, content_type, attrs \\ %{}),
    do: item!(ext, content_type, &File.write!(&1, "bytes"), attrs)

  defp job(item), do: %{media_item_id: item.id, org_id: item.org_id}

  # The status is in the log, and nothing else of the answer.
  defp status_only!(log) do
    assert log =~ "{:http_error, 403}"
    refute log =~ @sentinel
  end

  test "a variant job that can't read the original" do
    item = image!()
    HookedStorage.install(%{fetch: {:error, @answer}})

    status_only!(
      capture_log(fn ->
        assert perform_job(VariantWorker, job(item)) == {:error, {:http_error, 403}}
      end)
    )
  end

  test "a variant job that can't store what it made" do
    item = image!()
    HookedStorage.install(%{store: {:error, @answer}})

    status_only!(
      capture_log(fn ->
        assert perform_job(VariantWorker, job(item)) == {:error, {:http_error, 403}}
      end)
    )
  end

  test "an A/V job that can't read the original" do
    item = file!(".mp4", "video/mp4")
    HookedStorage.install(%{fetch_range: {:error, @answer}})

    status_only!(
      capture_log(fn ->
        assert perform_job(AVWorker, job(item)) == {:error, {:http_error, 403}}
      end)
    )
  end

  test "a staged upload's cleanup" do
    HookedStorage.install(%{delete_private: {:error, @answer}})

    assert perform_job(StagedUploadCleanup, %{key: "direct-uploads/a", org_id: nil}) ==
             {:error, {:http_error, 403}}
  end

  test "a change of audience that can't move the file" do
    item = file!(".pdf", "application/pdf")
    HookedStorage.install(%{store_private: {:error, @answer}})

    assert {:error, error} =
             CMS.update_media_item(item, %{audience: :member}, authorize?: false)

    status_only!(Exception.message(error))
    refute inspect(error.errors) =~ @sentinel
  end

  test "a change of audience whose copy can't be read back" do
    item = file!(".pdf", "application/pdf")
    HookedStorage.install(%{fetch_private_range: {:error, @answer}})

    log =
      capture_log(fn ->
        assert {:error, error} =
                 CMS.update_media_item(item, %{audience: :member}, authorize?: false)

        refute inspect(error.errors) =~ @sentinel
      end)

    assert log =~ "could not be read back"
    refute log =~ @sentinel
  end

  test "a file no longer used that can't be deleted" do
    item = image!()
    HookedStorage.install(%{delete: {:error, @answer}})

    status_only!(
      capture_log(fn ->
        assert :ok = KilnCMS.Media.VariantFiles.delete(item.storage_key, :public, item)
      end)
    )
  end

  test "an edit that was refused, whose copy can't be deleted" do
    item = image!()

    :ok = CMS.destroy_media_item(item, authorize?: false)
    HookedStorage.install(%{delete: {:error, @answer}})

    status_only!(
      capture_log(fn ->
        assert {:error, _} = Transform.apply(item, :rotate_left, authorize?: false)
      end)
    )
  end

  test "an image transform that can't be kept" do
    item = image!()
    {:ok, params} = ImageTransform.parse("w_640,ar_16:9,fm_webp")
    {:ok, plan} = ImageTransform.plan(item, params, nil)
    HookedStorage.install(%{store: {:error, @answer}})

    status_only!(capture_log(fn -> assert {:ok, _} = Derivatives.render(item, plan) end))
  end

  test "a reaped upload whose private file can't be deleted" do
    item = file!(".mp4", "video/mp4", %{quarantined: true})
    HookedStorage.install(%{delete_private: {:error, @answer}})
    status_only!(capture_log(fn -> assert QuarantineReaper.reap(item, "test") end))
  end

  test "the S3 witness" do
    previous = Application.get_env(:kiln_cms, Witness.S3)
    Application.put_env(:kiln_cms, Witness.S3, bucket: "kiln-witness")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:kiln_cms, Witness.S3, previous),
        else: Application.delete_env(:kiln_cms, Witness.S3)
    end)

    Req.Test.stub(KilnCMS.Storage.S3, &Plug.Conn.send_resp(&1, 403, @sentinel))

    assert Witness.S3.publish("org/1.json", "{}") == {:error, {:http_error, 403}}
    assert Witness.S3.fetch("org/1.json") == {:error, {:http_error, 403}}
    assert {:error, error} = Witness.S3.list("org")
    refute inspect(error) =~ @sentinel
  end
end
