defmodule Mix.Tasks.Kiln.Test.FastTest do
  # The task entry point configures the worker's VM-wide environment.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Kiln.Test.Fast

  test "rejects invalid sizes and seeds before starting any workers" do
    for count <- ["0", "-1", "9"] do
      assert_raise Mix.Error, ~r/partitions/, fn -> Fast.run(["--partitions", count]) end
    end

    assert_raise Mix.Error, ~r/seed/, fn -> Fast.run(["--seed", "-1"]) end
  end
end

defmodule KilnCMS.Test.TimingsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias KilnCMS.Test.Timings

  @moduletag :tmp_dir

  test "does not report a partial profile as a completed run", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "1.jsonl"), row("one", "passed", 123))
    File.write!(Path.join(dir, "2.jsonl.partial"), row("two", "passed", 456))

    assert_raise Mix.Error, ~r/Missing completed profile/, fn ->
      Timings.summarize!(dir, 42, [%{index: 1}, %{index: 2}])
    end

    refute File.exists?(Path.join(dir, "summary.json"))
  end

  test "reports the seed, wall times, module totals and every status", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "1.jsonl"), [
      row("one", "passed", 1_000_000),
      row("two", "passed", 500_000)
    ])

    File.write!(Path.join(dir, "2.jsonl"), [
      row("three", "excluded", 0),
      row("four", "skipped", 0)
    ])

    output =
      capture_io(fn ->
        Timings.summarize!(dir, 42, [%{index: 1, ms: 2100}, %{index: 2, ms: 700}])
      end)

    assert output =~ "1.5s  Example"
    assert output =~ "1.0s  Example one"

    assert %{
             "seed" => 42,
             "partitions" => [%{"ms" => 2100}, %{"ms" => 700}],
             "totals" => %{"passed" => 2, "excluded" => 1, "skipped" => 1},
             "module_us" => %{"Example" => 1_500_000}
           } = dir |> Path.join("summary.json") |> File.read!() |> Jason.decode!()
  end

  defp row(name, status, us) do
    [Jason.encode!(%{module: "Example", test: name, status: status, us: us}), "\n"]
  end
end
