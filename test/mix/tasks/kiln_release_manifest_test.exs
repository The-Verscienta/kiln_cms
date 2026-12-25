defmodule Mix.Tasks.Kiln.Release.ManifestTest do
  @moduledoc """
  `mix kiln.release.manifest`: the command `release.yml` runs for a pushed tag.
  `Kiln.Release.ManifestTest` covers what a manifest says; this covers the
  task around it.
  """
  # Swaps `Mix.shell/1`, which is process-global.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Kiln.Release.Manifest, as: Task

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Mix.shell()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(previous) end)

    version = Mix.Project.config()[:version]
    changelog = Path.join(dir, "CHANGELOG.md")
    File.write!(changelog, "## [#{version}] - 2027-01-06\n\n### Security\n\n- **A fix.**\n")

    declarations = Path.join(dir, "release_manifest.exs")
    File.write!(declarations, ~s|%{"#{version}" => %{operator_action: []}}\n|)

    %{
      version: version,
      args: ["--changelog", changelog, "--declarations", declarations],
      declarations: declarations
    }
  end

  test "prints the manifest for the version in mix.exs", %{version: version, args: args} do
    Task.run(args ++ ["--released-at", "2027-01-06T14:00:00Z"])

    assert_received {:mix_shell, :info, [json]}
    manifest = Jason.decode!(json)
    assert manifest["version"] == version
    assert manifest["released_at"] == "2027-01-06T14:00:00Z"
    assert manifest["security"]["fix"] == true
  end

  test "--out writes the file", %{tmp_dir: dir, version: version, args: args} do
    out = Path.join(dir, "manifest.json")
    Task.run(args ++ ["--tag", "v" <> version, "--out", out])

    assert_received {:mix_shell, :info, [message]}
    assert message =~ "wrote"
    assert Jason.decode!(File.read!(out))["version"] == version
  end

  test "refuses a tag that names another release", %{args: args} do
    assert_raise Mix.Error, ~r/the tag names 0\.0\.1 but mix\.exs is at/, fn ->
      Task.run(args ++ ["--tag", "v0.0.1"])
    end
  end

  test "names every problem, and where to read about them", %{
    version: version,
    args: args,
    declarations: declarations
  } do
    File.write!(declarations, ~s|%{"#{version}" => %{rollback: "x", auto_apply: 3}}\n|)

    error = assert_raise Mix.Error, fn -> Task.run(args) end
    assert error.message =~ "no manifest for v#{version}"
    assert error.message =~ "unknown key :rollback"
    assert error.message =~ ":auto_apply must be"
    assert error.message =~ ~s(docs/releasing.md, "The release manifest")
  end

  test "refuses a bad time and an unknown argument", %{args: args} do
    assert_raise Mix.Error, ~r/is not an ISO-8601 time/, fn ->
      Task.run(args ++ ["--released-at", "tomorrow"])
    end

    assert_raise Mix.Error, ~r/unknown argument/, fn -> Task.run(args ++ ["--force"]) end
  end
end
