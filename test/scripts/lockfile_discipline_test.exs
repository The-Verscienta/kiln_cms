defmodule KilnCMS.Scripts.LockfileDisciplineTest do
  @moduledoc """
  What gets installed is what was committed, and installing it runs nobody's
  code (#3910):

    * CI and the release image fetch Mix dependencies with `--check-locked`
    * no npm project runs install scripts, and no lockfile gains a package
      that has one without it being listed here
    * every npm lockfile is in `.github/dependabot.yml`, for advisory PRs only

  The Dockerfile and the workflows are read as files: neither can run here.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  # Packages with an install script, by lockfile. fsevents is optional, macOS
  # only, and works without its script (it ships a prebuilt binary).
  @install_scripts %{
    "assets" => [],
    "clients/js" => ["fsevents"],
    "e2e" => ["fsevents"],
    "examples/astro-blog" => ["fsevents"]
  }

  # `ignore-scripts` in its `.npmrc` would also skip its `prepublishOnly` gate.
  @no_npmrc "clients/js"

  defp read(path), do: File.read!(Path.join(@root, path))

  defp npm_projects do
    {out, 0} = System.cmd("git", ["ls-files", ":(glob)**/package-lock.json"], cd: @root)
    out |> String.split("\n", trim: true) |> Enum.map(&Path.dirname/1) |> Enum.sort()
  end

  # `{file, working directory, command line}` for every line of every `run:`.
  defp run_lines do
    files =
      Path.wildcard(Path.join(@root, ".github/workflows/*.yml")) ++
        [Path.join(@root, ".github/actions/setup-mix/action.yml")]

    for file <- files,
        yaml = YamlElixir.read_from_file!(file),
        job <- Map.values(yaml["jobs"] || %{"action" => yaml["runs"]}),
        default = get_in(job, ["defaults", "run", "working-directory"]) || ".",
        %{"run" => run} = step <- job["steps"] || [],
        line <- String.split(run, "\n"),
        line = String.trim(line),
        not String.starts_with?(line, "#") do
      {Path.basename(file), step["working-directory"] || default, line}
    end
  end

  test "every `mix deps.get` in a workflow holds to the lock" do
    gets = Enum.filter(run_lines(), fn {_, _, line} -> line =~ "deps.get" end)

    assert length(gets) >= 15
    assert Enum.reject(gets, fn {_, _, line} -> line =~ "--check-locked" end) == []
  end

  test "the image holds to the lock, unless an overlay's dependencies came without one" do
    assert [_, step] = Regex.run(~r/^RUN (if .*?mix deps\.get.*?fi)$/ms, read("Dockerfile"))

    tmp = Path.join(System.tmp_dir!(), "deps-get-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(tmp) end)
    File.mkdir_p!(Path.join(tmp, "config"))
    File.write!(Path.join(tmp, "mix"), "#!/bin/sh\necho \"mix $*\"\n")
    File.chmod!(Path.join(tmp, "mix"), 0o755)

    run = fn ->
      {out, 0} =
        System.cmd("sh", ["-c", step],
          cd: tmp,
          env: [{"PATH", tmp <> ":" <> System.get_env("PATH")}, {"MIX_ENV", "prod"}]
        )

      out |> String.split("\n", trim: true) |> List.last()
    end

    locked = "mix deps.get --only prod --check-locked"

    assert run.() == locked

    File.write!(Path.join(tmp, "config/project_deps.exs"), "[]")
    assert run.() == "mix deps.get --only prod"

    File.write!(Path.join(tmp, "config/project.lock"), "%{}")
    assert run.() == locked
  end

  test "every npm project installs without scripts" do
    for dir <- npm_projects(), dir != @no_npmrc do
      assert read(Path.join(dir, ".npmrc")) =~ ~r/^ignore-scripts=true$/m
    end

    refute File.exists?(Path.join([@root, @no_npmrc, ".npmrc"]))

    installs =
      for {file, @no_npmrc, line} <- run_lines(), line =~ ~r/npm (ci|install)/, do: {file, line}

    assert Enum.sort(installs) == [
             {"ci.yml", "npm ci --ignore-scripts"},
             {"release-clients.yml", "npm ci --ignore-scripts"}
           ]
  end

  test "no package with an install script arrives unnoticed" do
    found =
      Map.new(npm_projects(), fn dir ->
        packages = dir |> Path.join("package-lock.json") |> read() |> Jason.decode!()

        scripts =
          for {path, %{"hasInstallScript" => true}} <- packages["packages"],
              do: path |> String.split("node_modules/") |> List.last()

        {dir, scripts |> Enum.uniq() |> Enum.sort()}
      end)

    assert found == @install_scripts
  end

  test "Dependabot opens npm PRs for advisories only, for every npm project" do
    updates = YamlElixir.read_from_string!(read(".github/dependabot.yml"))["updates"]

    assert Enum.map(updates, & &1["package-ecosystem"]) == ["github-actions", "npm"]
    npm = List.last(updates)

    assert Enum.sort(npm["directories"]) == Enum.map(npm_projects(), &("/" <> &1))
    assert npm["open-pull-requests-limit"] == 0

    assert Enum.map(npm["groups"], fn {_, group} -> group["applies-to"] end) == [
             "security-updates"
           ]
  end
end
