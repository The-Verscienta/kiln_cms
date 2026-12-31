defmodule KilnCMS.Test.Timings do
  @moduledoc """
  ExUnit formatter for local test profiles. Writes one JSON object per test
  without logging test parameters, captured output or failure details.
  """
  use GenServer

  @impl true
  def init(_opts) do
    directory =
      Application.get_env(
        :kiln_cms,
        __MODULE__,
        Path.join(Mix.Project.build_path(), "kiln_timings")
      )

    File.mkdir_p!(directory)
    partition = System.get_env("MIX_TEST_PARTITION", "local")
    name = String.replace(partition, ~r/[^a-zA-Z0-9_-]/, "_")
    path = Path.join(directory, "#{name}.jsonl")
    {:ok, {File.open!(path <> ".partial", [:write, :binary]), path}}
  end

  @impl true
  def handle_cast({:test_finished, test}, {io, _path} = state) do
    row = %{
      file: Path.relative_to_cwd(test.tags.file),
      module: inspect(test.module),
      test: Atom.to_string(test.name),
      async: test.tags[:async],
      us: test.time,
      status: if(test.state == nil, do: :passed, else: elem(test.state, 0))
    }

    :ok = IO.binwrite(io, [Jason.encode_to_iodata!(row), "\n"])
    {:noreply, state}
  end

  def handle_cast({:suite_finished, _times}, {io, path} = state) do
    :ok = File.close(io)
    File.rename!(path <> ".partial", path)
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  @doc "Read only complete profiles. A formatter crash must not look like a short run."
  def summarize!(dir, seed, partitions) do
    rows =
      Enum.flat_map(partitions, fn %{index: index} ->
        path = Path.join(dir, "#{index}.jsonl")
        unless File.regular?(path), do: Mix.raise("Missing completed profile #{path}")
        path |> File.stream!() |> Enum.map(&Jason.decode!/1)
      end)

    totals = Enum.frequencies_by(rows, & &1["status"])
    Mix.shell().info("Test totals: #{inspect(totals)}")
    if Map.get(totals, "passed", 0) == 0, do: Mix.raise("No tests passed")

    modules =
      Enum.reduce(rows, %{}, fn row, acc ->
        Map.update(acc, row["module"], row["us"], &(&1 + row["us"]))
      end)

    summary = %{seed: seed, partitions: partitions, totals: totals, module_us: modules}
    File.write!(Path.join(dir, "summary.json"), Jason.encode!(summary, pretty: true))

    slowest("Modules by cumulative test time", modules)
    slowest("Slowest tests", Enum.map(rows, &{&1["module"] <> " " <> &1["test"], &1["us"]}))
  end

  defp slowest(title, pairs) do
    Mix.shell().info(title)

    pairs
    |> Enum.sort_by(&elem(&1, 1), :desc)
    |> Enum.take(10)
    |> Enum.each(fn {label, us} ->
      Mix.shell().info("  #{Float.round(us / 1_000_000, 3)}s  #{label}")
    end)
  end
end
