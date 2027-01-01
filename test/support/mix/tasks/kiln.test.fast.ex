defmodule Mix.Tasks.Kiln.Test.Fast do
  @moduledoc """
  Run the default suite in separate BEAMs, like the CI test matrix.

      mix kiln.test.fast
      mix kiln.test.fast --partitions 3 --seed 123 --cover
      mix kiln.test.fast --partitions 1 test/kiln_cms_web/role_expiry_test.exs

  Each worker uses its own numbered test database, temp directory, upload
  roots, failure manifest and timing report. Run one matrix at a time per
  PostgreSQL server. Use fewer partitions on machines with limited memory.
  Reports and logs live under the test build's kiln_runs directory.
  """
  use Mix.Task

  alias KilnCMS.Storage.Local
  alias KilnCMS.Test.Timings

  @shortdoc "Run tests in local partitions and report the slowest tests and modules"
  @switches [partitions: :integer, seed: :integer, cover: :boolean]

  @impl Mix.Task
  def run(args) do
    if Mix.env() != :test, do: Mix.raise("kiln.test.fast requires MIX_ENV=test")
    {opts, paths} = OptionParser.parse!(args, strict: @switches)
    count = Keyword.get(opts, :partitions, min(4, max(1, div(System.schedulers_online(), 4))))
    if count not in 1..8, do: Mix.raise("--partitions must be between 1 and 8")

    seed = Keyword.get_lazy(opts, :seed, fn -> :rand.uniform(1_000_000) - 1 end)
    if seed < 0, do: Mix.raise("--seed must be non-negative")

    if System.get_env("MIX_TEST_PARTITION") do
      worker(count, seed, opts[:cover], paths)
    else
      matrix(count, seed, opts[:cover], paths)
    end
  end

  defp matrix(count, seed, cover, paths) do
    Mix.Task.run("compile")
    id = "#{System.system_time(:millisecond)}-#{System.pid()}"
    dir = Path.join([Mix.Project.build_path(), "kiln_runs", id])
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    schedulers = max(1, div(System.schedulers_online(), count))
    info("Running #{count} partitions with #{schedulers} schedulers each, seed #{seed}")
    info("Logs and timings in #{Path.relative_to_cwd(dir)}")

    args =
      ["--partitions", to_string(count), "--seed", to_string(seed)] ++
        if(cover, do: ["--cover"], else: []) ++ paths

    results =
      1..count
      |> Task.async_stream(&launch(&1, schedulers, dir, args),
        timeout: :infinity,
        max_concurrency: count,
        ordered: false
      )
      |> Enum.to_list()

    unless Enum.all?(results, &match?({:ok, %{status: 0}}, &1)),
      do: Mix.raise("Test partition failed. See #{dir}")

    partitions = results |> Enum.map(&elem(&1, 1)) |> Enum.sort_by(& &1.index)
    Timings.summarize!(dir, seed, partitions)

    if cover,
      do: Mix.Task.run("kiln.coverage.merge", ["--dir", dir, "--shards", to_string(count)])
  end

  defp launch(index, schedulers, dir, args) do
    part = to_string(index)
    log = Path.join(dir, "#{part}.log")

    tmp =
      Path.join(
        System.tmp_dir!(),
        "kiln-#{System.pid()}-#{part}-#{Base.url_encode64(:crypto.strong_rand_bytes(6))}"
      )

    File.mkdir!(tmp)
    File.chmod!(tmp, 0o700)
    started = System.monotonic_time(:millisecond)

    try do
      env = [
        {"KILN_TEST_TMP", tmp},
        {"MIX_TEST_PARTITION", part},
        {"KILN_TEST_RUN_DIR", dir}
      ]

      {_, status} =
        System.cmd(
          "elixir",
          ["--erl", "+S #{schedulers}:#{schedulers}", "-S", "mix", "kiln.test.fast" | args],
          env: env,
          into: File.stream!(log),
          stderr_to_stdout: true
        )

      elapsed = System.monotonic_time(:millisecond) - started
      info("Partition #{part} finished in #{elapsed / 1000}s (exit #{status}) — #{log}")
      %{index: index, ms: elapsed, status: status}
    after
      File.rm_rf!(tmp)
    end
  end

  defp worker(count, seed, cover, paths) do
    dir =
      System.get_env("KILN_TEST_RUN_DIR") ||
        Mix.raise("Unset MIX_TEST_PARTITION before running kiln.test.fast")

    part = System.fetch_env!("MIX_TEST_PARTITION")
    unless part in Enum.map(1..count, &to_string/1), do: Mix.raise("Invalid MIX_TEST_PARTITION")

    # Mix locates its cross-VM build lock under the original TMPDIR. Switching
    # before compilation races the LiveView compiler's colocated assets.
    Mix.Task.run("app.config")
    tmp = System.fetch_env!("KILN_TEST_TMP")
    System.put_env([{"TMPDIR", tmp}, {"TMP", tmp}, {"TEMP", tmp}])

    Application.put_env(:ex_unit, :failures_manifest_path, Path.join(dir, "#{part}.failures"),
      persistent: true
    )

    Application.put_env(:kiln_cms, Timings, dir)
    storage = Application.get_env(:kiln_cms, Local, [])

    Application.put_env(
      :kiln_cms,
      Local,
      Keyword.merge(storage,
        root: Path.join(System.tmp_dir!(), "public"),
        private_root: Path.join(System.tmp_dir!(), "private")
      )
    )

    args =
      [
        "--partitions",
        to_string(count),
        "--seed",
        to_string(seed),
        "--formatter",
        "ExUnit.CLIFormatter",
        "--formatter",
        inspect(Timings)
      ] ++ paths

    # Instrument exactly as ExCoveralls.start/2 does. Analyze the union once,
    # avoiding a full source scan and JSON report in every worker.
    if cover do
      Mix.Task.run("ash.setup", ["--quiet"])
      ExCoveralls.Cover.compile(Mix.Project.compile_path())
    end

    Mix.Task.run("test", args)

    if cover do
      :ok = ExCoveralls.Cover.export(Path.join(dir, "#{part}.coverdata"))
    end
  end

  defp info(text), do: Mix.shell().info(text)
end
