defmodule KilnCMS.ReleaseReprocessAvTest do
  @moduledoc """
  `mix kiln.media.reprocess_av` and `KilnCMS.Release.reprocess_av/1`, its twin
  for a release (#3295). What they pick up is `KilnCMS.Media.Regeneration`'s
  and tested there; this pins what the two entry points add.
  """
  # async: false — scans the library of the default site.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureIO

  alias KilnCMS.Release

  defp audio! do
    Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
      filename: "a.mp3",
      content_type: "audio/mpeg",
      storage_key: "a.mp3",
      url: "/uploads/a.mp3"
    })
  end

  defp run(fun) do
    test = self()
    out = capture_io(fn -> send(test, {:result, fun.()}) end)
    assert_received {:result, result}
    {result, out}
  end

  test "the release function enqueues and prints the report" do
    item = audio!()

    {result, out} = run(fn -> Release.reprocess_av() end)

    assert {:ok, %{scanned: 1, missing: 1, enqueued: 1}} = result
    assert out =~ "Enqueued 1 of 1"
    assert_enqueued(worker: KilnCMS.Media.AVWorker, args: %{media_item_id: item.id})
  end

  test "on a node that is not serving it refuses, enqueues nothing and points at rpc" do
    audio!()

    {result, out} = run(fn -> Release.run_reprocess_av([], false) end)

    assert {:error, message} = result
    assert message =~ "bin/kiln_cms rpc"
    assert out =~ message
    refute_enqueued(worker: KilnCMS.Media.AVWorker)
  end

  test "the task takes the site it's given" do
    audio!()
    other = KilnCMS.OrgFixtures.org("reprocess-av")

    {_result, out} = run(fn -> Mix.Tasks.Kiln.Media.ReprocessAv.run(["--org", other.id]) end)

    assert out =~ "Enqueued 0 of 0"
    assert out =~ other.id
  end
end
