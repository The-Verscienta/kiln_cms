defmodule KilnCMS.Scripts.PublishGateTest do
  @moduledoc """
  `scripts/release/publish_gate.sh` decides whether `release.yml` publishes an
  image after its dependency audit (#3908). No pull request can run that
  workflow, so the decision is a script and is asserted here, and so is the
  wiring that makes the image job obey it.
  """
  use ExUnit.Case, async: true

  # CI's `backup_scripts_portability` job runs this file under bash 3.2
  # (`--only shell_portability`).
  @moduletag :shell_portability

  @root Path.expand("../..", __DIR__)
  @script Path.join(@root, "scripts/release/publish_gate.sh")

  defp gate(env) do
    env =
      Map.merge(%{ref: "refs/tags/v1.2.3", event: "push", audit: "success", override: ""}, env)

    System.cmd("bash", [@script],
      stderr_to_stdout: true,
      env: [
        {"REF", env.ref},
        {"EVENT", env.event},
        {"AUDIT_RESULT", env.audit},
        {"OVERRIDE", env.override}
      ]
    )
  end

  test "a green audit publishes a release and a candidate" do
    assert {"The dependency audit passed.\n", 0} = gate(%{})
    assert {_, 0} = gate(%{ref: "refs/tags/v2.0.0-rc.1"})
  end

  test "a pushed tag is refused on anything but a green audit" do
    for result <- ["failure", "cancelled", "skipped", ""] do
      assert {out, 1} = gate(%{audit: result})
      assert out =~ "no image is published for v1.2.3"
      assert out =~ "gh workflow run release.yml --ref v1.2.3 -f audit_override="
    end
  end

  test "a push cannot carry an override" do
    assert {_, 1} = gate(%{audit: "failure", override: "please"})
  end

  test "a run by hand with a reason publishes, and says why on one line" do
    assert {out, 0} =
             gate(%{
               event: "workflow_dispatch",
               audit: "failure",
               override: "  no fix yet,\n`plug` is not reachable $(id)  "
             })

    assert out ==
             "**Published although the dependency audit ended as \"failure\".** " <>
               "Reason given: `no fix yet, 'plug' is not reachable $(id)`\n"
  end

  test "a run by hand on a green audit publishes and records the reason" do
    assert {"The dependency audit passed.\nRun by hand. Reason given: `lost image`\n", 0} =
             gate(%{event: "workflow_dispatch", override: "lost image"})
  end

  test "a blank reason is no reason" do
    for reason <- ["", "   ", "\n\t "] do
      assert {_, 1} = gate(%{event: "workflow_dispatch", audit: "failure", override: reason})
    end
  end

  test "nothing but a release tag is published, whatever the audit and the reason" do
    for ref <- [
          "",
          "v1.2.3",
          "refs/heads/main",
          "refs/heads/v1.2.3",
          "refs/tags/v1.2",
          "refs/tags/va.b.c",
          "refs/tags/v1.2.3 x",
          "refs/tags/client-js-v1.2.3"
        ] do
      assert {out, 1} = gate(%{ref: ref})
      assert out =~ "is not a release tag"

      assert {_, 1} = gate(%{ref: ref, event: "workflow_dispatch", override: "why"})
    end
  end

  describe "release.yml" do
    setup do
      %{
        workflow: YamlElixir.read_from_file!(Path.join(@root, ".github/workflows/release.yml"))
      }
    end

    test "publishes only behind the gate, which waits for the audit", %{workflow: workflow} do
      jobs = workflow["jobs"]

      assert Map.keys(jobs) |> Enum.sort() == ["audit", "gate", "image", "manifest"]
      assert jobs["audit"]["uses"] == "./.github/workflows/dependency-audit.yml"
      assert jobs["audit"]["with"] == %{"scope" => "shipped"}

      assert jobs["gate"]["needs"] == "audit"
      assert [_checkout, %{"run" => run}] = jobs["gate"]["steps"]
      assert run =~ "scripts/release/publish_gate.sh"

      assert jobs["image"]["needs"] == ["gate", "manifest"]

      assert jobs["image"]["if"] ==
               "${{ !cancelled() && needs.gate.result == 'success' && needs.manifest.result == 'success' }}"
    end

    # "Re-run failed jobs" on `image` alone would reuse an old green audit.
    test "the image job refuses a gate that ran in an earlier attempt", %{workflow: workflow} do
      %{"gate" => gate, "image" => image} = workflow["jobs"]

      assert gate["outputs"]["attempt"] == "${{ steps.decide.outputs.attempt }}"
      assert [%{"run" => run, "env" => %{"GATE_ATTEMPT" => attempt}} | _] = image["steps"]
      assert attempt == "${{ needs.gate.outputs.attempt }}"

      check = fn gate_attempt ->
        env = [{"GATE_ATTEMPT", gate_attempt}, {"GITHUB_RUN_ATTEMPT", "2"}]
        {_, status} = System.cmd("bash", ["-e", "-c", run], env: env, stderr_to_stdout: true)
        status
      end

      assert Enum.map(["2", "1", ""], check) == [0, 1, 1]
    end

    # `id-token` and `attestations` sign the image's provenance (#3909).
    test "only the image job can write packages or sign", %{workflow: workflow} do
      assert workflow["permissions"] == %{"contents" => "read"}

      assert for({name, %{"permissions" => perms}} <- workflow["jobs"], do: {name, perms}) ==
               [
                 {"image",
                  %{
                    "contents" => "read",
                    "packages" => "write",
                    "id-token" => "write",
                    "attestations" => "write"
                  }}
               ]
    end

    test "the image job waits for the release environment's approval", %{workflow: workflow} do
      assert %{"environment" => %{"name" => "release"}} = workflow["jobs"]["image"]
    end
  end
end
