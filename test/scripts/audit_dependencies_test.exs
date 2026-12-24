defmodule KilnCMS.Scripts.AuditDependenciesTest do
  @moduledoc """
  `scripts/ci/audit_dependencies.sh` (#3908, #3910), against stubbed `mix`,
  `npm` and `git clone` in a scratch repository: which lockfiles it audits,
  that one red lock hides no other, and that a check which could not look at
  anything is a failure rather than a pass.
  """
  use ExUnit.Case, async: true

  @moduletag :shell_portability
  @moduletag :tmp_dir

  @root Path.expand("../..", __DIR__)
  @script Path.join(@root, "scripts/ci/audit_dependencies.sh")

  # Each stub logs `<dir>: <command>` and fails when a line of $STUB_FAIL is
  # contained in that.
  @stub ~S"""
  #!/usr/bin/env bash
  here="${PWD#"$(cd "$STUB_REPO" && pwd -P)"}"
  call="${here#/}: $(basename "$0") $*"
  echo "$call" >>"$STUB_LOG"
  while IFS= read -r pattern; do
    [ -n "$pattern" ] || continue
    case "$call" in *"$pattern"*) echo "$STUB_OUTPUT"; exit 1 ;; esac
  done <<<"${STUB_FAIL:-}"
  """

  @git ~S"""
  #!/usr/bin/env bash
  if [ "$1" = clone ]; then
    echo clone >>"$STUB_LOG"
    [ "${STUB_CLONE:-ok}" = down ] && exit 128
    db="${!#}"
    mkdir -p "$db/.git" "$db/packages/plug"
    [ "${STUB_CLONE:-ok}" = empty ] || touch "$db/packages/plug/1.yml"
    exit 0
  fi
  exec "$REAL_GIT" "$@"
  """

  setup %{tmp_dir: tmp} do
    repo = Path.join(tmp, "repo")
    bin = Path.join(tmp, "bin")

    for lock <-
          ~w[mix.lock clients/one/mix.lock sdk/one/mix.lock assets/package-lock.json clients/js/package-lock.json] do
      path = Path.join(repo, lock)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "")
    end

    File.mkdir_p!(bin)

    for {name, body} <- [{"mix", @stub}, {"npm", @stub}, {"git", @git}] do
      File.write!(Path.join(bin, name), body)
      File.chmod!(Path.join(bin, name), 0o755)
    end

    {_, 0} = System.cmd("git", ["init", "-q"], cd: repo)
    {_, 0} = System.cmd("git", ["add", "."], cd: repo)

    %{repo: repo, bin: bin, log: Path.join(tmp, "calls"), out: Path.join(tmp, "out")}
  end

  defp audit(ctx, args, env \\ []) do
    {output, status} =
      System.cmd("bash", [@script | args],
        cd: ctx.repo,
        stderr_to_stdout: true,
        env:
          [
            {"PATH", ctx.bin <> ":" <> System.get_env("PATH")},
            {"REAL_GIT", System.find_executable("git")},
            {"HOME", ctx.tmp_dir},
            {"STUB_REPO", ctx.repo},
            {"STUB_LOG", ctx.log},
            {"STUB_OUTPUT", "stub failed"},
            {"AUDIT_OUT", ctx.out},
            {"AUDIT_RETRY_DELAY", "0"}
          ] ++ env
      )

    calls =
      if File.exists?(ctx.log), do: ctx.log |> File.read!() |> String.split("\n", trim: true)

    {output, status, calls || []}
  end

  test "--all runs every check on every lockfile", ctx do
    assert {out, 0, calls} = audit(ctx, ["--all"])
    assert out =~ "Every lockfile is clean."

    assert Enum.sort(calls) ==
             Enum.sort([
               "clone",
               ": mix deps.get --check-locked",
               ": mix deps.audit --path .",
               ": mix hex.audit",
               "clients/one: mix deps.get --check-locked",
               ": mix deps.audit --path clients/one",
               "clients/one: mix hex.audit",
               "sdk/one: mix deps.get --check-locked",
               ": mix deps.audit --path sdk/one",
               "sdk/one: mix hex.audit",
               "assets: npm audit --package-lock-only --audit-level=high",
               "clients/js: npm audit --package-lock-only --audit-level=high"
             ])

    assert File.read!(Path.join(ctx.out, "findings.txt")) == ""
  end

  # `mix deps.audit` is the root project's task, for every lock. With no cached
  # deps/ it can't run until the root's own dependencies are downloaded.
  test "--all downloads the root project's dependencies before any audit", ctx do
    assert {_, 0, ["clone", ": mix deps.get --check-locked" | rest]} = audit(ctx, ["--all"])
    assert ": mix deps.audit --path clients/one" in rest
  end

  test "--shipped audits the root lock, and assets without dev dependencies", ctx do
    assert {_, 0, calls} = audit(ctx, ["--shipped"])

    assert calls == [
             "clone",
             ": mix deps.get --check-locked",
             ": mix deps.audit --path .",
             ": mix hex.audit",
             "assets: npm audit --package-lock-only --audit-level=high --omit=dev"
           ]
  end

  test "a red lock fails the audit after the others were checked, and is named", ctx do
    hex = """
    Advisories:
      plug 1.20.5 - EEF-CVE-2026-155471 (LOW)
        aka: CVE-2026-155471, GHSA-98gh-x2cw-f3v8
    """

    assert {out, 1, calls} =
             audit(ctx, ["--all"], [
               {"STUB_FAIL", "sdk/one: mix hex.audit\nassets: npm"},
               {"STUB_OUTPUT", hex}
             ])

    assert "clients/js: npm audit --package-lock-only --audit-level=high" in calls
    assert out =~ "::error::sdk/one: mix hex.audit failed"
    assert out =~ "2 check(s) failed:"

    findings = File.read!(Path.join(ctx.out, "findings.txt"))

    assert findings =~
             "sdk/one: mix hex.audit (CVE-2026-155471, EEF-CVE-2026-155471, GHSA-98gh-x2cw-f3v8, plug 1.20.5)\n"

    assert findings =~ "assets: npm audit"

    assert File.read!(Path.join(ctx.out, "report.txt")) =~
             "== sdk/one: mix hex.audit\nAdvisories:"
  end

  test "a retirement, which has no advisory id, is named by its package", ctx do
    assert {_, 1, _} =
             audit(ctx, ["--shipped"], [
               {"STUB_FAIL", "mix hex.audit"},
               {"STUB_OUTPUT", "Retired:\n  old_dep 0.1.0 - (deprecated) use new_dep"}
             ])

    assert File.read!(Path.join(ctx.out, "findings.txt")) == ".: mix hex.audit (old_dep 0.1.0)\n"
  end

  test "a lock that deps.get would change fails", ctx do
    assert {_, 1, calls} = audit(ctx, ["--shipped"], [{"STUB_FAIL", "deps.get"}])
    # A download that failed looks the same, so it is tried three times.
    assert Enum.count(calls, &(&1 == ": mix deps.get --check-locked")) == 3
  end

  test "an advisory database that did not arrive, or is empty, is a failure", ctx do
    for state <- ["down", "empty"] do
      assert {out, 1, _} = audit(ctx, ["--shipped"], [{"STUB_CLONE", state}])
      assert out =~ "fetch_advisories failed"
      File.rm_rf!(Path.join(ctx.tmp_dir, ".local"))
    end
  end

  test "a wrong scope is a usage error, not a pass", ctx do
    for args <- [[], ["--none"], ["all"], ["--list"]] do
      assert {_, 2, []} = audit(ctx, args)
    end
  end

  test "a repository with no lockfile is not clean", ctx do
    {_, 0} = System.cmd("git", ["rm", "-rq", "--cached", "."], cd: ctx.repo)
    assert {out, 2, []} = audit(ctx, ["--all"])
    assert out =~ "nothing to audit"
  end

  describe "this repository" do
    defp list(scope) do
      {out, 0} = System.cmd("bash", [@script, scope, "--list"], cd: @root)
      String.split(out, "\n", trim: true)
    end

    test "--all covers every committed lockfile" do
      {files, 0} = System.cmd("git", ["ls-files"], cd: @root)

      committed =
        files
        |> String.split("\n", trim: true)
        |> Enum.filter(&(Path.basename(&1) in ["mix.lock", "package-lock.json"]))

      assert length(committed) >= 9
      assert Enum.sort(list("--all")) == Enum.sort(committed)
    end

    test "--shipped names lockfiles that exist" do
      for lock <- list("--shipped"), do: assert(File.exists?(Path.join(@root, lock)))
    end
  end
end
