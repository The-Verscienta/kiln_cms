defmodule KilnCMS.Scripts.ReleaseManifestScriptsTest do
  @moduledoc """
  The shell around the release manifest and the withdrawal statement
  (ADR 0121): `scripts/release/stamp_manifest.sh`,
  `scripts/release/withdrawal.sh`, and the parts of `release.yml` and
  `withdraw-release.yml` that decide who may sign what. A workflow cannot be
  run from a test, so the decisions live in scripts and in a job graph that
  is asserted here.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @stamp Path.join(@root, "scripts/release/stamp_manifest.sh")
  @withdrawal Path.join(@root, "scripts/release/withdrawal.sh")

  missing = Enum.reject(["bash", "jq"], &System.find_executable/1)
  if missing != [], do: @moduletag(skip: "needs #{Enum.join(missing, ", ")} on PATH")

  # 2027-01-15T08:00:00Z
  @now "1800000000"

  defp sh(script, args, env \\ [{"NOW_EPOCH", @now}]),
    do: System.cmd("bash", [script | args], env: env, stderr_to_stdout: true)

  describe "stamp_manifest.sh" do
    @describetag :tmp_dir

    defp stamp(dir, manifest, env \\ [{"NOW_EPOCH", @now}]) do
      path = Path.join(dir, "manifest.json")
      File.write!(path, Jason.encode!(manifest))
      sh(@stamp, [path], env)
    end

    test "moves released_at to now and not_before by the same amount", %{tmp_dir: dir} do
      manifest = %{
        "version" => "1.19.1",
        "released_at" => "2027-01-06T14:00:00Z",
        "security" => %{"fix" => true, "advisories" => []},
        "auto_apply" => %{
          "from" => ">= 1.19.0 and < 1.19.1",
          "not_before" => "2027-01-06T20:00:00Z"
        }
      }

      assert {out, 0} = stamp(dir, manifest)
      stamped = Jason.decode!(out)

      assert stamped["released_at"] == "2027-01-15T08:00:00Z"
      # Still six hours after the release, however long the approval took.
      assert stamped["auto_apply"]["not_before"] == "2027-01-15T14:00:00Z"

      assert Map.drop(stamped, ["released_at", "auto_apply"]) ==
               Map.drop(manifest, ["released_at", "auto_apply"])

      assert stamped["auto_apply"]["from"] == manifest["auto_apply"]["from"]
    end

    test "a manifest with no auto_apply gains none", %{tmp_dir: dir} do
      manifest = %{"version" => "1.19.0", "released_at" => "2027-01-06T14:00:00Z"}

      assert {out, 0} = stamp(dir, manifest)
      assert Jason.decode!(out) == %{manifest | "released_at" => "2027-01-15T08:00:00Z"}
    end

    test "reads what the builder writes", %{tmp_dir: dir} do
      {:ok, manifest} =
        Kiln.Release.Manifest.build("v1.19.1",
          changelog: "## [1.19.1] - 2027-01-06\n\n### Security\n\n- **A fix.**\n",
          declarations: %{"1.19.1" => %{auto_apply: %{delay_hours: 1}}},
          released_at: ~U[2027-01-06 14:00:00Z]
        )

      path = Path.join(dir, "built.json")
      File.write!(path, Kiln.Release.Manifest.encode!(manifest))

      assert {out, 0} = sh(@stamp, [path])
      assert Jason.decode!(out)["auto_apply"]["not_before"] == "2027-01-15T09:00:00Z"
    end

    test "fails on a missing file, a bad clock, and a manifest it cannot read", %{tmp_dir: dir} do
      assert {_, 2} = sh(@stamp, [Path.join(dir, "nope.json")])

      assert {_, 2} =
               stamp(dir, %{"released_at" => "2027-01-06T14:00:00Z"}, [{"NOW_EPOCH", "soon"}])

      assert {_, status} = stamp(dir, %{"released_at" => "yesterday"})
      assert status != 0
    end
  end

  describe "withdrawal.sh" do
    test "writes the statement" do
      assert {out, 0} = sh(@withdrawal, ["1.19.1", "Breaks sign-in on sites with SSO"])

      assert Jason.decode!(out) == %{
               "schema" => 1,
               "version" => "1.19.1",
               "withdrawn_at" => "2027-01-15T08:00:00Z",
               "scope" => "auto_apply",
               "reason" => "Breaks sign-in on sites with SSO"
             }
    end

    test "the reason is data, whatever it holds" do
      reason = ~s|"}, "version": "9.9.9", $(id) `id` \\ '|
      assert {out, 0} = sh(@withdrawal, ["1.19.1", reason])
      assert %{"version" => "1.19.1", "reason" => ^reason} = Jason.decode!(out)
    end

    test "only a final release can be withdrawn" do
      for version <- ["v1.19.1", "1.19", "1.19.1-rc.1", "01.2.3", "latest", "1.19.1 "] do
        assert {out, 2} = sh(@withdrawal, [version, "why"])
        assert out =~ "VERSION must be a final release"
      end
    end

    test "the reason is one line of 1 to 300 characters" do
      assert {_, 2} = sh(@withdrawal, ["1.19.1", ""])
      assert {_, 2} = sh(@withdrawal, ["1.19.1", "   "])
      assert {_, 2} = sh(@withdrawal, ["1.19.1", "two\nlines"])
      assert {_, 2} = sh(@withdrawal, ["1.19.1", String.duplicate("x", 301)])
      assert {_, 0} = sh(@withdrawal, ["1.19.1", String.duplicate("x", 300)])
      assert {_, 2} = sh(@withdrawal, ["1.19.1"])
    end
  end

  describe "release.yml" do
    setup do
      %{
        jobs:
          YamlElixir.read_from_file!(Path.join(@root, ".github/workflows/release.yml"))["jobs"]
      }
    end

    test "the manifest is built where nothing can be published or signed", %{jobs: jobs} do
      manifest = jobs["manifest"]

      # The workflow's own default, `contents: read`, and no environment.
      refute Map.has_key?(manifest, "permissions")
      refute Map.has_key?(manifest, "environment")
      refute Map.has_key?(manifest, "needs")

      runs = for %{"run" => run} <- manifest["steps"], do: run
      assert Enum.any?(runs, &(&1 =~ "mix kiln.migrations.check --patch-release"))
      assert Enum.any?(runs, &(&1 =~ ~s(mix kiln.release.manifest --tag "$REF")))
    end

    test "the image job signs the manifest for the digest it pushed, after its provenance",
         %{jobs: jobs} do
      steps = jobs["image"]["steps"]
      names = Enum.map(steps, & &1["name"])

      order =
        Enum.map(
          [
            "Build and push",
            "Attest build provenance",
            "Fetch the release manifest",
            "Set the manifest's clock to now",
            "Attest the release manifest"
          ],
          fn name -> Enum.find_index(names, &(&1 == name)) end
        )

      assert Enum.all?(order, &is_integer/1), inspect(names)
      assert order == Enum.sort(order)

      attest = Enum.find(steps, &(&1["name"] == "Attest the release manifest"))

      assert attest["with"] == %{
               "subject-name" => "ghcr.io/the-verscienta/kiln_cms",
               "subject-digest" => "${{ steps.build.outputs.digest }}",
               "predicate-type" => "https://kilncms.dev/attestations/release-manifest/v1",
               "predicate-path" => "${{ runner.temp }}/release-manifest.json",
               "push-to-registry" => true
             }

      assert jobs["image"]["environment"]["name"] == "release"
    end
  end

  describe "withdraw-release.yml" do
    setup do
      workflow =
        YamlElixir.read_from_file!(Path.join(@root, ".github/workflows/withdraw-release.yml"))

      %{workflow: workflow, job: workflow["jobs"]["withdraw"]}
    end

    test "is started by hand, takes a reason and no version", %{workflow: workflow} do
      # YAML 1.1 reads the bare key `on` as true.
      triggers = workflow["on"] || workflow[true]
      assert Map.keys(triggers) == ["workflow_dispatch"]
      assert Map.keys(triggers["workflow_dispatch"]["inputs"]) == ["reason"]
    end

    test "signs behind the release approval", %{job: job} do
      assert job["environment"] == %{"name" => "release"}

      assert job["permissions"] == %{
               "contents" => "read",
               "packages" => "write",
               "id-token" => "write",
               "attestations" => "write"
             }
    end

    test "the version is the tag it was run from, and only a final release's", %{job: job} do
      %{"run" => run} = Enum.find(job["steps"], &(&1["name"] == "Read the version from the ref"))

      read = fn ref ->
        out = Path.join(System.tmp_dir!(), "kiln-withdraw-#{System.unique_integer([:positive])}")
        File.write!(out, "")

        {_, status} =
          System.cmd("bash", ["-e", "-c", run],
            env: [{"REF", ref}, {"GITHUB_OUTPUT", out}],
            stderr_to_stdout: true
          )

        written = File.read!(out)
        File.rm!(out)
        {status, written}
      end

      # `[[ =~ ]]` with BASH_REMATCH is bash 3.2 and later.
      assert read.("refs/tags/v1.19.1") == {0, "version=1.19.1\n"}

      for ref <- [
            "refs/heads/main",
            "refs/tags/v1.19.1-rc.1",
            "refs/tags/kiln_plugin-v1.8.1",
            "refs/tags/v1.19",
            "refs/heads/v1.19.1"
          ] do
        assert {1, ""} = read.(ref)
      end
    end

    test "checks the digest is the release before signing for it", %{job: job} do
      names = Enum.map(job["steps"], & &1["name"])

      find =
        Enum.find_index(names, &(&1 == "Find the release image, and check it is the release"))

      attest = Enum.find_index(names, &(&1 == "Attest the withdrawal"))
      assert find < attest

      %{"run" => run} = Enum.at(job["steps"], find)
      assert run =~ "gh attestation verify"
      assert run =~ ~s(--signer-workflow "$GITHUB_REPOSITORY/.github/workflows/release.yml")
      assert run =~ ~s(--source-ref "refs/tags/v$VERSION")
      assert run =~ "--deny-self-hosted-runners"

      assert Enum.at(job["steps"], attest)["with"]["predicate-type"] ==
               "https://kilncms.dev/attestations/release-withdrawal/v1"

      assert Enum.at(job["steps"], attest)["with"]["subject-digest"] ==
               "${{ steps.image.outputs.digest }}"
    end
  end
end
