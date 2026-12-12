defmodule KilnCMS.Scripts.CheckShardMarkersTest do
  @moduledoc """
  `scripts/ci/check_shard_markers.sh` is the part of ci.yml's required
  `Compile, lint, scan & test` gate that counts the `test` shards' success
  markers (#2525). GitHub has dropped whole matrix jobs from a run, and a job
  that never existed leaves `needs.test.result` at `success`; a workflow cannot
  be run from a test, so the count lives in a script and is asserted here: a
  run with a shard's job removed fails, naming that shard and the whole-run
  re-run.
  """
  use ExUnit.Case, async: true

  # CI's `backup_scripts_portability` job runs this file under bash 3.2
  # (`--only shell_portability`).
  @moduletag :shell_portability
  @moduletag :tmp_dir

  @script Path.expand("../../scripts/ci/check_shard_markers.sh", __DIR__)

  defp check(dir, args) do
    System.cmd("bash", [@script, dir | args], stderr_to_stdout: true)
  end

  defp mark(dir, shards),
    do: for(n <- shards, do: File.write!(Path.join(dir, "shard-ok-#{n}"), "1"))

  test "every shard's marker present passes", %{tmp_dir: dir} do
    mark(dir, 1..6)

    assert {"All 6 test shards reported success.\n", 0} = check(dir, ["6", "123"])
  end

  test "a shard GitHub never scheduled fails, naming it and the whole-run re-run",
       %{tmp_dir: dir} do
    mark(dir, [1, 3, 5, 6])

    assert {out, 1} = check(dir, ["6", "42673799478"])
    assert out =~ "::error::Test shard(s) 2, 4 of 6 did not report success."
    assert out =~ "`gh run rerun 42673799478`"
    assert out =~ "(`--failed`) cannot recreate a job that never existed"
  end

  test "no markers at all (the download failed or matched nothing) fails",
       %{tmp_dir: dir} do
    assert {out, 1} = check(Path.join(dir, "absent"), ["2"])
    assert out =~ "Test shard(s) 1, 2 of 2 did not report success."
    assert out =~ "`gh run rerun <run id>`"
  end

  test "a marker beyond the count does not stand in for a missing one", %{tmp_dir: dir} do
    mark(dir, [1, 2, 7])

    assert {out, 1} = check(dir, ["3"])
    assert out =~ "Test shard(s) 3 of 3"
  end

  test "a bad count is a usage error, not a pass", %{tmp_dir: dir} do
    assert {_, 2} = check(dir, ["0"])
    assert {_, 2} = check(dir, ["six"])
    assert {_, 2} = check(dir, [])
  end
end
